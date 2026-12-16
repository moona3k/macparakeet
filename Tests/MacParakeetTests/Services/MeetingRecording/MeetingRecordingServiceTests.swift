import AVFoundation
import Foundation
import XCTest
@testable import MacParakeetCore

final class MeetingRecordingServiceTests: XCTestCase {
    func testCaptureHandoffAndFailedPlaybackMetadataNeverStartCleanedMicWriter() async throws {
        let audio = MockMeetingAudioCaptureService()
        let scheduled = MeetingMicConditionerFactoryProbe()
        let service = MeetingRecordingService(
            audioCaptureService: audio, audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            cleanedMicrophoneReadinessScheduler: { _, _, _, _, _, _, _, _ in
                _ = scheduled.make()
                return .notScheduled(reason: .rawNoAECAssets)
            }
        )
        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await audio.yield(.microphoneBuffer(buffer, time))
        await audio.yield(.systemBuffer(buffer, time))
        let capture = try await service.stopCapture()
        defer { try? FileManager.default.removeItem(at: capture.folderURL) }
        XCTAssertEqual(scheduled.buildCount, 0, "No derived writer may precede queue admission")
        do {
            _ = try await capture.preparePlayback(
                using: ThrowingMeetingAudioFileConverter(), fileManager: .init(RejectPlaybackMetadataFileManager())
            )
            XCTFail("Expected fallback metadata write failure")
        } catch {}
        XCTAssertTrue(MeetingRecordingOutput.isViablePlaybackFile(at: capture.mixedAudioURL))
        XCTAssertNil(
            try MeetingRecordingMetadataStore.load(from: capture.folderURL).captureReport?.playbackFallbackSource)
        XCTAssertEqual(scheduled.buildCount, 0, "Failed preparation must leave no unowned cleaned writer")
        let reloaded = try MeetingRecordingCapture.load(from: capture.folderURL) {
            StreamingMeetingEchoSuppressor(
                processor: MeetingAecNLMSProcessor(), referenceDelaySamples: 120)
        }
        let output = try await reloaded.preparePlayback(using: ThrowingMeetingAudioFileConverter())
        XCTAssertNotNil(output.captureReport?.playbackFallbackSource)
        XCTAssertEqual(output.captureReport?.quality, .partial)
        XCTAssertEqual(scheduled.buildCount, 0, "Retry must reconstruct work instead of using the old callback")
        let decision = try await output.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 10, durationMultiplier: 0, capSeconds: 10)
        )
        XCTAssertEqual(decision.reason, .cleanedUsed)
        XCTAssertTrue(MeetingRecordingOutput.isViablePlaybackFile(at: decision.url))
        XCTAssertEqual(
            try MeetingRecordingMetadataStore.load(from: capture.folderURL).captureReport,
            output.captureReport
        )
    }

    func testQueuedCaptureReconcilesMissingSourceBeforePlaybackAndSTT() async throws {
        let audio = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: audio, audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(), micConditionerFactory: { PassthroughMicConditioner() }
        )
        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await audio.yield(.microphoneBuffer(buffer, time))
        await audio.yield(.systemBuffer(buffer, time))
        let capture = try await service.stopCapture()
        defer { try? FileManager.default.removeItem(at: capture.folderURL) }
        try FileManager.default.removeItem(at: capture.systemAudioURL)
        let reloaded = try MeetingRecordingCapture.load(from: capture.folderURL)
        let output = try await reloaded.preparePlayback(using: MockMeetingAudioFileConverter())
        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertNil(output.sourceAlignment.system, "Final STT must not attempt the missing track")
        XCTAssertEqual(output.captureReport?.quality, .partial)
        XCTAssertEqual(output.captureReport?.sources.first { $0.source == .system }?.status, .unavailable)
        XCTAssertEqual(
            try MeetingRecordingMetadataStore.load(from: capture.folderURL).sourceAlignment, output.sourceAlignment)
        XCTAssertTrue(MeetingRecordingOutput.isViablePlaybackFile(at: output.mixedAudioURL))
    }

    func testNextCaptureWritesAudioWhilePreviousPlaybackIsBlocked() async throws {
        try await assertNextCaptureSurvivesPlayback(.success)
    }

    func testPlaybackFallbackCannotResetNextCapture() async throws {
        try await assertNextCaptureSurvivesPlayback(.fallback)
    }

    func testCancelledPlaybackCannotResetNextCaptureOrRunFallback() async throws {
        try await assertNextCaptureSurvivesPlayback(.cancelled)
    }

    private func assertNextCaptureSurvivesPlayback(_ outcome: GatedPlaybackConverter.Outcome) async throws {
        let audio = MockMeetingAudioCaptureService()
        let converter = GatedPlaybackConverter(outcome: outcome)
        let service = MeetingRecordingService(
            audioCaptureService: audio, audioConverter: converter,
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        try await service.startRecording(title: "A")
        await service.updateNotes("A notes")
        let firstType = UUID()
        await service.updateMeetingType(firstType)
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await audio.yield(.microphoneBuffer(buffer, time))
        await audio.yield(.systemBuffer(buffer, time))
        guard case .capture(let first) = try await service.stopForFinalization() else {
            return XCTFail("Production stop must hand off sources before playback")
        }
        defer { try? FileManager.default.removeItem(at: first.folderURL) }
        let lock = try XCTUnwrap(MeetingRecordingLockFileStore().read(folderURL: first.folderURL))
        XCTAssertEqual(lock.state, .awaitingTranscription)
        XCTAssertEqual(lock.notes, "A notes")
        XCTAssertEqual(first.metadata.meetingTypeId, firstType)
        let stub = first.makeProcessingTranscription()
        XCTAssertNil(stub.durationMs)
        XCTAssertNil(stub.fileSizeBytes)
        XCTAssertEqual(stub.filePath, first.mixedAudioURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.mixedAudioURL.path))
        let preparation = Task { try await first.preparePlayback(using: converter) }
        defer { converter.release.signal() }
        try await containmentBeforeDeadline { await converter.entered.wait() }

        try await service.startRecording(title: "B")
        let secondID = await service.activeSessionID
        await service.updateNotes("B notes")
        await service.updateMeetingType(nil)
        // Even a stale UI callback already queued before B started is scoped.
        await service.updateNotes("stale A notes", for: first.sessionID)
        await service.updateMeetingType(firstType, for: first.sessionID)
        await audio.yield(.microphoneBuffer(buffer, time))
        await audio.yield(.systemBuffer(buffer, time))
        if outcome == .cancelled { preparation.cancel() }
        converter.release.signal()
        do {
            let output = try await containmentBeforeDeadline { try await preparation.value }
            XCTAssertNotEqual(outcome, .cancelled)
            XCTAssertEqual(output.sessionID, first.sessionID)
            XCTAssertEqual(output.userNotes, "A notes")
            XCTAssertEqual(output.captureReport?.playbackFallbackSource != nil, outcome == .fallback)
        } catch is CancellationError {
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.mixedAudioURL.path))
        }
        let stillActiveID = await service.activeSessionID
        XCTAssertEqual(stillActiveID, secondID)
        let second = try await service.stopCapture()
        defer { try? FileManager.default.removeItem(at: second.folderURL) }
        XCTAssertEqual(second.displayName, "B")
        XCTAssertEqual(second.lock.notes, "B notes")
        XCTAssertNil(second.metadata.meetingTypeId)
        XCTAssertGreaterThan(second.metadata.sourceAlignment.microphone?.writtenFrameCount ?? 0, 0)
        XCTAssertGreaterThan(second.metadata.sourceAlignment.system?.writtenFrameCount ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.microphoneAudioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.systemAudioURL.path))
    }

    func testStopOwnsSettlementAndConcurrentDiscardCannotDeleteSavedAudio() async throws {
        let capture = MockMeetingAudioCaptureService(holdStop: true)
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: capture,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await capture.yield(.systemBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
        let stop = Task { try await service.stopRecording() }
        defer { Task { await capture.releaseStop() } }
        try await containmentBeforeDeadline { await capture.waitForStopCall() }
        let discard = Task { await service.cancelRecording() }
        do {
            try await service.startRecording()
            XCTFail("A replacement must not start while the previous writer is settling")
        } catch MeetingAudioError.alreadyRunning {}
        await capture.releaseStop()
        let output = try await containmentBeforeDeadline { try await stop.value }
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        try await containmentBeforeDeadline { await discard.value }
        let stopCount = await capture.stopCallCount
        XCTAssertEqual(stopCount, 1)
        XCTAssertTrue(lockStore.deletes.isEmpty)
        let duration = try await playableAudioDuration(at: output.mixedAudioURL)
        XCTAssertGreaterThan(duration, 0.9)
    }

    func testMissingMicrophoneAndLostSystemConvergeOnSavedCaptureInEitherOrder() async throws {
        for timeoutFirst in [false, true] {
            let capture = MockMeetingAudioCaptureService(
                startReport: .init(
                    sourceMode: .microphoneAndSystem, microphoneState: .starting, systemState: .ready
                ))
            let service = MeetingRecordingService(
                audioCaptureService: capture,
                audioConverter: MockMeetingAudioFileConverter(),
                sttTranscriber: CountingMeetingSTTClient(),
                micConditionerFactory: { PassthroughMicConditioner() }
            )
            try await service.startRecording()
            let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
            await capture.yield(.systemBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
            let unavailable = MeetingAudioCaptureEvent.sourceStartupState(source: .microphone, state: .unavailable)
            let interrupted = MeetingAudioCaptureEvent.sourceInterrupted(
                source: .system, error: .systemAudioStreamStopped("test"))
            await capture.yield(timeoutFirst ? unavailable : interrupted)
            await capture.yield(timeoutFirst ? interrupted : unavailable)
            for _ in 0..<100 {
                if await service.captureMode == .stopped { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let mode = await service.captureMode
            XCTAssertEqual(mode, .stopped)
            let output = try await service.stopRecording()
            defer { try? FileManager.default.removeItem(at: output.folderURL) }
            XCTAssertNotNil(output.sourceAlignment.system)
            XCTAssertEqual(output.captureReport?.quality, .partial)
        }
    }

    func testMicrophoneRecoveredAfterFailedStartJoinsLiveSessionWithOffset() async throws {
        // Issue #1223: the capture service retries a failed microphone start and
        // reports the recovered source as ready mid-session.
        let capture = MockMeetingAudioCaptureService(
            startReport: .init(
                sourceMode: .microphoneAndSystem, microphoneState: .unavailable, systemState: .ready
            ))
        let service = MeetingRecordingService(
            audioCaptureService: capture,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        try await service.startRecording()
        let systemBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await capture.yield(.sourceStartupState(source: .microphone, state: .unavailable))
        await capture.yield(.systemBuffer(systemBuffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
        for _ in 0..<100 {
            if await service.systemLevel > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let healthBeforeRecovery = await service.captureHealth
        XCTAssertEqual(healthBeforeRecovery.microphone.status, .unavailable)

        await capture.yield(.sourceStartupState(source: .microphone, state: .ready))
        await capture.yield(.microphoneStarted(report: .init(requestedMode: .raw, effectiveMode: .raw)))
        let micBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await capture.yield(.microphoneBuffer(micBuffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 103))))
        for _ in 0..<100 {
            if await service.captureHealth.microphone.status == .live { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let healthAfterRecovery = await service.captureHealth
        XCTAssertEqual(healthAfterRecovery.microphone.status, .live)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let microphoneTrack = try XCTUnwrap(output.sourceAlignment.microphone)
        XCTAssertGreaterThanOrEqual(microphoneTrack.startOffsetMs, 2_900)
        let microphoneReport = try XCTUnwrap(output.captureReport?.sources.first { $0.source == .microphone })
        XCTAssertNotEqual(microphoneReport.status, .unavailable)
    }

    func testRealCaptureSavesTwoSystemMeetingsWithoutSettlingOldMicrophone() async throws {
        let microphone = ContainmentMicrophone(holdStart: true)
        defer { microphone.releaseStart() }
        let capture = MeetingAudioCaptureService(
            microphoneCapture: microphone,
            systemAudioCaptureFactory: { ContainmentSystemAudio() },
            startupTimeout: .milliseconds(150)
        )
        let service = MeetingRecordingService(
            audioCaptureService: capture,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        for mode in [MeetingAudioSourceMode.microphoneAndSystem, .systemOnly] {
            try await containmentBeforeDeadline { try await service.startRecording(title: nil, sourceMode: mode) }
            let output = try await containmentBeforeDeadline { try await service.stopRecording() }
            defer { try? FileManager.default.removeItem(at: output.folderURL) }
            XCTAssertNotNil(output.sourceAlignment.system)
            XCTAssertNil(output.sourceAlignment.microphone)
            let duration = try await playableAudioDuration(at: output.mixedAudioURL)
            XCTAssertGreaterThan(duration, 0)
            XCTAssertFalse(microphone.startSettled)
            XCTAssertEqual(microphone.startCount, 1)
        }
    }

    func testFailedStartPreservesEarlySourceAudioForRecovery() async throws {
        let capture = BlockingStartMeetingAudioCaptureService(startError: .captureStartupTimedOut)
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: capture,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        let start = Task { try await service.startRecording() }
        defer { Task { await capture.releaseStart() } }
        await capture.waitForStartCall()
        let folder = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folder) }
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await capture.yield(.systemBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
        await capture.releaseStart()
        do { try await start.value; XCTFail("Expected original startup failure") } catch MeetingAudioError
            .captureStartupTimedOut
        {}
        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        let duration = try await playableAudioDuration(at: folder.appendingPathComponent("system-raw.m4a"))
        XCTAssertGreaterThan(duration, 0.9)
    }

    func testPendingStartWritesAndDurableStopPreservesSystemAudio() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        let start = Task { try await service.startRecording() }
        defer { Task { await captureService.releaseStart() } }
        await captureService.waitForStartCall()
        await captureService.yield(.captureStarting(sourceMode: .microphoneAndSystem))
        await captureService.yield(.sourceStartupState(source: .microphone, state: .starting))
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await captureService.yield(.systemBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
        // Reading health proves the stream is consumed before the start call returns.
        for _ in 0..<100 {
            if await service.systemLevel > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let health = await service.captureHealth
        XCTAssertEqual(health.microphone.status, .starting)
        XCTAssertEqual(health.system.status, .live)
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertNil(output.sourceAlignment.microphone)
        XCTAssertNotNil(output.sourceAlignment.system)
        XCTAssertEqual(output.captureReport?.quality, .partial)
        let playableDuration = try await playableAudioDuration(at: output.mixedAudioURL)
        XCTAssertGreaterThan(playableDuration, 0.9)
        await captureService.releaseStart()
        do { try await start.value; XCTFail("Stopped startup must not revive") } catch is CancellationError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.mixedAudioURL.path))
        XCTAssertTrue(lockStore.deletes.isEmpty)
    }

    func testPendingStartDiscardStillDeletesWrittenAudio() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        let start = Task { try await service.startRecording() }
        defer { Task { await captureService.releaseStart() } }
        await captureService.waitForStartCall()
        await captureService.yield(.captureStarting(sourceMode: .microphoneAndSystem))
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000))
        await captureService.yield(.systemBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))))
        for _ in 0..<100 {
            if await service.systemLevel > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let folder = try XCTUnwrap(lockStore.writes.first?.folderURL)
        await service.cancelRecording()
        await captureService.releaseStart()
        do { try await start.value; XCTFail("Discarded startup must not succeed") } catch is CancellationError {}
        XCTAssertFalse(lockStore.deletes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testStopBeforeCaptureStartCancelsStartAndAllowsReplacement() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService(holdEvents: true)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        let start = Task { try await service.startRecording() }
        defer {
            Task {
                await captureService.releaseEvents()
                await captureService.releaseStart()
            }
        }
        await captureService.waitForEventsCall()
        let stop = Task { try await service.stopRecording() }
        try await containmentBeforeDeadline { await captureService.waitForStopCall() }
        await captureService.releaseEvents()
        do {
            try await start.value
            XCTFail("Settlement-owned start must not start capture")
        } catch is CancellationError {}
        do {
            _ = try await stop.value
            XCTFail("Empty settlement stop has no audio")
        } catch MeetingAudioError.noAudioCaptured {}
        let cancelledStartCount = await captureService.startCallCount
        XCTAssertEqual(cancelledStartCount, 0)

        let replacement = Task { try await service.startRecording() }
        try await containmentBeforeDeadline { await captureService.waitForStartCall() }
        await captureService.releaseStart()
        try await replacement.value
        let replacementStartCount = await captureService.startCallCount
        XCTAssertEqual(replacementStartCount, 1)
        await service.cancelRecording()
    }

    func testCaptureDiagnosticsRetainsOnlyMatchingStoppedSession() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() }
        )
        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25, sampleRate: 48_000))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await captureService.yield(.microphoneBuffer(buffer, time))
        await captureService.yield(.systemBuffer(buffer, time))
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let diagnostics = await service.captureDiagnostics(for: output.sessionID)
        XCTAssertEqual(diagnostics?.captureStartCompleted, true)
        XCTAssertEqual(diagnostics?.sourceMode, .microphoneAndSystem)
        XCTAssertEqual(diagnostics?.microphoneFrames, 16_000)
        XCTAssertEqual(diagnostics?.systemFrames, 16_000)
        let unrelatedDiagnostics = await service.captureDiagnostics(for: UUID())
        XCTAssertNil(unrelatedDiagnostics)
    }

    func testStartRecordingWritesLockFileBeforeCaptureStarts() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()

        XCTAssertEqual(lockStore.writes.count, 1)
        let startCallCount = await captureService.startCallCount
        XCTAssertEqual(startCallCount, 1)
        XCTAssertEqual(lockStore.writes.first?.file.displayName.isEmpty, false)

        await service.cancelRecording()
    }

    func testStartRecordingCleansUpWhenLockWriteFails() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        lockStore.errorToThrow = TestError.lockWriteFailed
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        do {
            try await service.startRecording()
            XCTFail("Expected lock write failure")
        } catch {
            let startCallCount = await captureService.startCallCount
            XCTAssertEqual(startCallCount, 0)
            let folderURL = try XCTUnwrap(lockStore.writeAttempts.first?.folderURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
        }

        lockStore.errorToThrow = nil
        try await service.startRecording()
        await service.cancelRecording()
    }

    func testCancelDuringAsyncStartMakesInFlightStartThrow() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        let startTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForStartCall()

        await service.cancelRecording()
        let isRecordingAfterCancel = await service.isRecording
        XCTAssertFalse(isRecordingAfterCancel)

        await captureService.releaseStart()
        do {
            try await startTask.value
            XCTFail("startRecording() must not report success after its session was cancelled")
        } catch is CancellationError {
            // Expected.
        }

        let isRecordingAfterStartReturned = await service.isRecording
        let stopCallCount = await captureService.stopCallCount
        XCTAssertFalse(isRecordingAfterStartReturned)
        XCTAssertEqual(stopCallCount, 1)
        XCTAssertGreaterThanOrEqual(lockStore.deletes.count, 1)
    }

    func testDurableStopDuringAsyncStartOwnsCleanupAndStaleStartDoesNotDeleteAgain() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        let startTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForStartCall()

        let activeSessionID = await service.activeSessionID
        let sessionID = try XCTUnwrap(activeSessionID)
        do {
            _ = try await service.stopRecording()
            XCTFail("Expected an empty partial start to contain no audio")
        } catch MeetingAudioError.noAudioCaptured {
            // The durable Stop path owns cleanup.
        }
        XCTAssertEqual(lockStore.deletes.count, 1)
        let diagnostics = await service.captureDiagnostics(for: sessionID)
        XCTAssertEqual(diagnostics?.captureStartCompleted, false)
        XCTAssertEqual(diagnostics?.microphoneFrames, 0)
        XCTAssertEqual(diagnostics?.systemFrames, 0)

        await captureService.releaseStart()
        do {
            try await startTask.value
            XCTFail("The stale start must not report success")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(lockStore.deletes.count, 1)
    }

    func testStartWhileCanceledAsyncStartIsUnwindingThrowsAlreadyRunning() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        let firstStartTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForStartCall()

        await service.cancelRecording()

        do {
            try await service.startRecording()
            XCTFail("Expected replacement start to be rejected while stale async start is unwinding")
        } catch let error as MeetingAudioError {
            guard case .alreadyRunning = error else {
                return XCTFail("Expected alreadyRunning, got \(error)")
            }
        }

        let startCallCountBeforeRelease = await captureService.startCallCount
        XCTAssertEqual(startCallCountBeforeRelease, 1)

        await captureService.releaseStart()
        do {
            try await firstStartTask.value
            XCTFail("startRecording() must not report success after cancellation")
        } catch is CancellationError {
            // Expected.
        }

        let secondStartTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForStartCall(count: 2)
        await captureService.releaseStart()
        try await secondStartTask.value

        let startCallCountAfterRetry = await captureService.startCallCount
        XCTAssertEqual(startCallCountAfterRetry, 2)
        await service.cancelRecording()
    }

    func testCancelDuringAsyncEventsSetupPreventsCaptureStart() async throws {
        let captureService = BlockingEventsMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        let startTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForEventsCall()

        await service.cancelRecording()
        let isRecordingAfterCancel = await service.isRecording
        XCTAssertFalse(isRecordingAfterCancel)

        await captureService.releaseEvents()
        do {
            try await startTask.value
            XCTFail("startRecording() must not continue into capture start after cancellation")
        } catch is CancellationError {
            // Expected.
        }

        let startCallCount = await captureService.startCallCount
        let stopCallCount = await captureService.stopCallCount
        XCTAssertEqual(startCallCount, 0)
        XCTAssertGreaterThanOrEqual(stopCallCount, 1)
        XCTAssertGreaterThanOrEqual(lockStore.deletes.count, 1)
    }

    func testTaskCancellationDuringAsyncEventsSetupReleasesLeaseAndState() async throws {
        let captureService = BlockingEventsMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let sttClient = LeasingMeetingSTTClient(
            selection: SpeechEngineSelection(engine: .whisper, language: "KO")
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore
        )

        let startTask = Task {
            try await service.startRecording()
        }
        await captureService.waitForEventsCall()

        startTask.cancel()
        await captureService.releaseEvents()

        do {
            try await startTask.value
            XCTFail("startRecording() must not report success after task cancellation")
        } catch is CancellationError {
            // Expected.
        }

        let isRecordingAfterCancellation = await service.isRecording
        let activeLeaseCount = await sttClient.activeLeaseCount
        let startCallCount = await captureService.startCallCount
        XCTAssertFalse(isRecordingAfterCancellation)
        XCTAssertEqual(activeLeaseCount, 0)
        XCTAssertEqual(startCallCount, 0)
        XCTAssertGreaterThanOrEqual(lockStore.deletes.count, 1)
    }

    func testStopRecordingKeepsAwaitingTranscriptionLockAfterStop() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)
    }

    func testStopRecordingFailsIfAwaitingTranscriptionLockWriteFails() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let conditionerProbe = MeetingMicConditionerFactoryProbe()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: {
                PassthroughMicConditioner()
            },
            cleanedMicConditionerFactory: {
                conditionerProbe.make()
            }
        )

        try await service.startRecording()
        let originalFolder = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: originalFolder) }
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.15))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        lockStore.errorToThrow = TestError.lockWriteFailed
        do {
            _ = try await service.stopRecording()
            XCTFail("Expected awaiting-transcription lock write failure")
        } catch let error as MeetingAudioError {
            guard case .storageFailed = error else {
                return XCTFail("Expected storageFailed, got \(error)")
            }
        }

        XCTAssertEqual(lockStore.writeAttempts.last?.file.state, .awaitingTranscription)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        XCTAssertEqual(conditionerProbe.buildCount, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: originalFolder.appendingPathComponent("microphone-cleaned.m4a").path))
        let isRecordingAfterFailure = await service.isRecording
        XCTAssertFalse(isRecordingAfterFailure)

        lockStore.errorToThrow = nil
        try await service.startRecording()
        await service.cancelRecording()
    }

    func testRecordingCapturesSpeechEngineSelectionAtStart() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let speechEngine = SpeechEngineSelection(engine: .whisper, language: "KO")
        let sttClient = LeasingMeetingSTTClient(selection: speechEngine)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let activeLeaseCountAfterStart = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterStart, 1)
        XCTAssertEqual(
            lockStore.writes.first?.file.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(output.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        XCTAssertEqual(metadata.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        XCTAssertEqual(
            lockStore.writes.last?.file.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        let activeLeaseCountAfterStop = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterStop, 0)
    }

    func testRecordingUsesLiveLeaseForPreviewAndDedicatedFinalEngine() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let liveSelection = SpeechEngineSelection(engine: .parakeet)
        let sttClient = LeasingMeetingSTTClient(
            selection: liveSelection
        )
        let finalSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore,
            finalSpeechEngineSelection: { finalSelection }
        )

        try await service.startRecording()

        let activePlan = await service.activeMeetingSpeechPlan
        XCTAssertEqual(activePlan, MeetingSpeechPlan(preview: liveSelection, final: finalSelection))
        let activeLiveSelection = await service.activeSpeechEngineSelection
        XCTAssertEqual(activeLiveSelection, liveSelection)
        XCTAssertEqual(lockStore.writes.first?.file.speechEngine, finalSelection)
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForRoutedLiveChunkSelection(sttClient)
        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [liveSelection])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertEqual(output.speechEngine, finalSelection)
        XCTAssertEqual(output.previewSpeechEngine, liveSelection)

        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.speechEngine, finalSelection)
        XCTAssertEqual(metadata.previewSpeechEngine, liveSelection)
    }

    func testPreviewUnsupportedLiveEngineStillHoldsLeaseAndCapturesFinalRoute() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let liveSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
        let finalSelection = SpeechEngineSelection(engine: .whisper, language: "ko")
        let sttClient = LeasingMeetingSTTClient(selection: liveSelection)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore,
            finalSpeechEngineSelection: { finalSelection }
        )

        try await service.startRecording()

        let activePlan = await service.activeMeetingSpeechPlan
        XCTAssertEqual(activePlan, MeetingSpeechPlan(preview: nil, final: finalSelection))
        let activeLeaseCount = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCount, 1)
        XCTAssertEqual(lockStore.writes.first?.file.speechEngine, finalSelection)

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        await service.cancelRecording()
        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [])

        let activeLeaseCountAfterCancel = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterCancel, 0)
    }

    func testRecordingKeepsSpeechPlanCapturedAtStartWhenFinalPreferenceChanges() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let liveSelection = SpeechEngineSelection(engine: .parakeet)
        let initialFinalSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
        let finalSelection = MeetingSpeechSelectionBox(initialFinalSelection)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: LeasingMeetingSTTClient(selection: liveSelection),
            lockFileStore: RecordingLockFileStore(),
            finalSpeechEngineSelection: { finalSelection.value }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        finalSelection.value = SpeechEngineSelection(engine: .whisper, language: "ko")

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(output.speechEngine, initialFinalSelection)
        XCTAssertEqual(output.previewSpeechEngine, liveSelection)
    }

    func testStoppedRecordingKeepsAwaitingTranscriptionLockWithoutSettlement() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let speechEngine = SpeechEngineSelection(engine: .whisper, language: "KO")
        let sttClient = LeasingMeetingSTTClient(selection: speechEngine)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let activeLeaseCountAfterStop = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterStop, 0)

        XCTAssertTrue(lockStore.deletes.isEmpty)
    }

    func testQueuedTranscriptionCleanupDoesNotReleaseActiveNextRecordingLease() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let speechEngine = SpeechEngineSelection(engine: .whisper, language: "KO")
        let sttClient = LeasingMeetingSTTClient(selection: speechEngine)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        let firstOutput = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: firstOutput.folderURL) }

        try await service.startRecording()
        let activeLeaseCountAfterSecondStart = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterSecondStart, 1)

        XCTAssertTrue(lockStore.deletes.isEmpty)

        await service.cancelRecording()
        let activeLeaseCountAfterSecondCancel = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterSecondCancel, 0)
    }

    func testLivePreviewUsesCapturedSpeechEngineSelection() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let speechEngine = SpeechEngineSelection(engine: .whisper, language: "KO")
        let sttClient = LeasingMeetingSTTClient(selection: speechEngine)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForRoutedLiveChunkSelection(sttClient)

        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [SpeechEngineSelection(engine: .whisper, language: "ko")])

        let output = try await service.stopRecording()
        try? FileManager.default.removeItem(at: output.folderURL)
    }

    /// PR #395's mechanism: the injected `isVadLiveChunkingEnabled` closure is
    /// consulted in `configureLiveChunkers`. The sibling tests all exercise the
    /// default `{ false }` path (→ `feature_disabled` → fixed chunker); this is
    /// the one test that proves `{ true }` flips the first guard. It asserts
    /// only the durable invariant — the decision is NOT `feature_disabled` —
    /// because the downstream reason (`non_parakeet_engine` / `vad_unavailable`
    /// / `mode=vad reason=started`) depends on the session engine and whether
    /// the Silero model happens to be cached on the machine. The full
    /// VAD-chunker install path is covered by
    /// `SpeechBoundaryMeetingLiveAudioChunkerTests`.
    func testRecordingWithVadEnabledConsultsInjectedFlag() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            isVadLiveChunkingEnabled: { true }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        let modeLine = try XCTUnwrap(
            log.split(whereSeparator: \.isNewline)
                .last { $0.contains("meeting_live_chunking_mode session=\(output.sessionID.uuidString)") },
            "expected a chunking-mode decision logged for this session"
        )
        XCTAssertFalse(
            modeLine.contains("reason=feature_disabled"),
            "flag-on recording must consult the injected closure, not short-circuit on feature_disabled"
        )
    }

    func testStopRecordingUsesLongestAlignedSourceAsPlayableFallbackWhenMixFails() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: ThrowingMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let writtenFolder = try XCTUnwrap(lockStore.writes.first?.folderURL)
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 8_000, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 32_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: writtenFolder) }

        XCTAssertEqual(output.folderURL, writtenFolder)
        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertEqual(output.sourceAlignment.system?.startOffsetMs, 1_000)
        XCTAssertLessThanOrEqual(
            abs((try XCTUnwrap(output.captureReport?.capturedDurationMs)) - 3_000),
            2
        )
        let playbackDuration = try await playableAudioDuration(at: output.mixedAudioURL)
        XCTAssertEqual(playbackDuration, 3, accuracy: 0.1)
        XCTAssertEqual(output.durationSeconds, playbackDuration, accuracy: 0.02)
        XCTAssertEqual(output.playableDurationMs, Int((playbackDuration * 1_000).rounded()))
        XCTAssertEqual(output.captureReport?.quality, .partial)
        XCTAssertEqual(output.captureReport?.playbackFallbackSource, .system)
        let metadata = try MeetingRecordingMetadataStore.load(from: writtenFolder)
        XCTAssertEqual(metadata.captureReport, output.captureReport)
        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)
    }

    func testWriterFinalizationPolicyAcceptsCompletedSources() throws {
        XCTAssertNoThrow(
            try MeetingRecordingService.requireSuccessfulWriterFinalization(
                MeetingAudioStorageWriter.FinalizationReport(failedSources: [])
            )
        )
    }

    func testWriterFinalizationPolicyRejectsFailedSourcesInStableOrder() {
        XCTAssertThrowsError(
            try MeetingRecordingService.requireSuccessfulWriterFinalization(
                MeetingAudioStorageWriter.FinalizationReport(
                    failedSources: [.system, .microphone]
                )
            )
        ) { error in
            guard
                let meetingError = error as? MeetingAudioError,
                case .storageFailed(let message) = meetingError
            else {
                return XCTFail("Expected storageFailed, got \(error)")
            }
            XCTAssertEqual(
                message,
                "Failed to finalize microphone,system meeting audio. "
                    + "The source files were preserved for recovery."
            )
        }
    }

    func testSourceInspectionFailuresPreserveBothSourcesAndReleaseSessionForRestart() async throws {
        for failure in SourceInspectionFailure.allCases {
            let capture = MockMeetingAudioCaptureService()
            let lockStore = RecordingLockFileStore()
            let stt = LeasingMeetingSTTClient(selection: .init(engine: .parakeet, language: "EN"))
            let service = MeetingRecordingService(
                audioCaptureService: capture,
                audioConverter: MockMeetingAudioFileConverter(),
                sttTranscriber: stt,
                lockFileStore: lockStore,
                fileManager: SourceInspectionFileManager(failure: failure),
                micConditionerFactory: { PassthroughMicConditioner() },
                sourceAudioFrameCount: { url in
                    if url.lastPathComponent == "system-raw.m4a" {
                        if failure == .audioOpen { throw CocoaError(.fileReadCorruptFile) }
                        if failure == .emptyWithFrames { return 0 }
                    }
                    return try AVAudioFile(forReading: url).length
                }
            )
            try await service.startRecording()
            let folder = try XCTUnwrap(lockStore.writes.first?.folderURL)
            defer { try? FileManager.default.removeItem(at: folder) }
            // Persist a real marker as well as tracking any deletion request.
            try MeetingRecordingLockFileStore().write(
                try XCTUnwrap(lockStore.writes.first?.file), folderURL: folder
            )
            let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
            await capture.yield(.microphoneBuffer(buffer, time))
            await capture.yield(.systemBuffer(buffer, time))
            do {
                _ = try await service.stopRecording()
                XCTFail("Expected recoverable inspection failure: \(failure)")
            } catch let error as MeetingAudioError {
                guard case .storageFailed = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            for name in ["microphone-raw.m4a", "system-raw.m4a", "recording.lock"] {
                XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
            }
            XCTAssertTrue(lockStore.deletes.isEmpty)
            let leases = await stt.activeLeaseCount
            let recording = await service.isRecording
            let sessionID = await service.activeSessionID
            XCTAssertEqual(leases, 0)
            XCTAssertFalse(recording)
            XCTAssertNil(sessionID)
            try await service.startRecording()
            let nextLeases = await stt.activeLeaseCount
            XCTAssertEqual(nextLeases, 1)
            await service.cancelRecording()
        }
    }

    func testWriterFinalizationFailurePreservesRecoveryArtifactsAndResetsService() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() },
            writerFinalizationReportTransform: { _ in
                MeetingAudioStorageWriter.FinalizationReport(
                    failedSources: [.microphone]
                )
            }
        )

        try await service.startRecording()
        let sessionID = await service.activeSessionID
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
            )
        )

        do {
            _ = try await service.stopRecording()
            XCTFail("Expected writer finalization failure")
        } catch let error as MeetingAudioError {
            guard case .storageFailed = error else {
                return XCTFail("Expected storageFailed, got \(error)")
            }
        }

        let isRecordingAfterFailure = await service.isRecording
        let diagnostics = await service.captureDiagnostics(for: try XCTUnwrap(sessionID))
        XCTAssertEqual(diagnostics?.captureStartCompleted, true)
        XCTAssertGreaterThan(diagnostics?.microphoneFrames ?? 0, 0)
        XCTAssertEqual(diagnostics?.systemFrames, 0)
        XCTAssertFalse(isRecordingAfterFailure)
        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: folderURL.appendingPathComponent("microphone-raw.m4a").path
            )
        )

        try await service.startRecording()
        let isRecordingAfterRestart = await service.isRecording
        XCTAssertTrue(isRecordingAfterRestart)
        await service.cancelRecording()
    }

    func testInactiveSourceTimeoutKeepsHealthyPlaybackWithoutReadingPendingSource() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneOnly)
        )
        let lockStore = RecordingLockFileStore()
        let fileManager = PendingSourceReadGuard()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            fileManager: fileManager,
            micConditionerFactory: { PassthroughMicConditioner() },
            writerFinalizationReportTransform: { report in
                .init(failedSources: report.failedSources, timedOutSources: [.system])
            }
        )
        try await service.startRecording(sourceMode: .microphoneOnly)
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        fileManager.forbidReads(at: folderURL.appendingPathComponent("system-raw.m4a"))
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100)))
        )

        let output = try await service.stopRecording()

        XCTAssertEqual(fileManager.attemptedReads, [])
        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertNil(output.sourceAlignment.system)
        XCTAssertNil(output.captureReport?.source(for: .system))
        let duration = try await playableAudioDuration(at: output.mixedAudioURL)
        XCTAssertEqual(duration, 1, accuracy: 0.1)
        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)
        let isRecording = await service.isRecording
        XCTAssertFalse(isRecording)
    }

    func testCancelPreservesArtifactsAndLockWhenSourceFinalizationTimesOut() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() },
            writerFinalizationReportTransform: { report in
                .init(failedSources: report.failedSources.union([.microphone]), timedOutSources: [.microphone])
            }
        )
        try await service.startRecording()
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100)))
        )

        await service.cancelRecording()

        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("microphone-raw.m4a").path))
        let isRecording = await service.isRecording
        XCTAssertFalse(isRecording)
    }

    func testEmptyStopPreservesArtifactsAndLockWhenUnwrittenSourceFinalizationTimesOut() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() },
            writerFinalizationReportTransform: { report in
                .init(failedSources: report.failedSources, timedOutSources: [.system])
            }
        )
        try await service.startRecording()
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folderURL) }

        do {
            _ = try await service.stopRecording()
            XCTFail("Expected no audio from an empty capture")
        } catch MeetingAudioError.noAudioCaptured {
        }

        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
        let isRecording = await service.isRecording
        XCTAssertFalse(isRecording)
    }

    func testFailedStartPreservesArtifactsAndLockWhenUnwrittenSourceFinalizationTimesOut() async throws {
        let captureService = BlockingStartMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore,
            micConditionerFactory: { PassthroughMicConditioner() },
            writerFinalizationReportTransform: { report in
                .init(failedSources: report.failedSources, timedOutSources: [.system])
            }
        )
        let startTask = Task { try await service.startRecording() }
        await captureService.waitForStartCall()
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        startTask.cancel()
        await captureService.releaseStart()

        do {
            try await startTask.value
            XCTFail("Expected cancelled startup to fail")
        } catch is CancellationError {
        }

        XCTAssertTrue(lockStore.deletes.isEmpty)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
        let isRecording = await service.isRecording
        XCTAssertFalse(isRecording)
    }

    func testStopRecordingWritesPrivacySafeCaptureHealthSummary() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(
                sourceMode: .microphoneAndSystem,
                microphone: MeetingMicrophoneCaptureStartReport(
                    requestedMode: .raw,
                    effectiveMode: .raw
                )
            )
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        for offset in 0..<1 {
            let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0 + Double(offset)))
            await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
            await captureService.yield(.systemBuffer(systemBuffer, time))
        }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        XCTAssertTrue(log.contains("meeting_recording_health session=\(output.sessionID.uuidString)"))
        XCTAssertTrue(log.contains("source_mode=microphone_and_system"))
        let healthLine = try XCTUnwrap(
            log.split(separator: "\n").last {
                $0.contains("meeting_recording_health session=\(output.sessionID.uuidString)")
            }
        )
        XCTAssertTrue(healthLine.contains("capture_start_completed=true"))
        XCTAssertTrue(log.contains("mic_started=true"))
        XCTAssertTrue(log.contains("requested_mic_mode=raw"))
        XCTAssertTrue(log.contains("effective_mic_mode=raw"))
        XCTAssertTrue(log.contains("mic_first_buffer=true"))
        XCTAssertTrue(log.contains("system_first_buffer=true"))
        XCTAssertTrue(log.contains("mic_bytes="))
        XCTAssertTrue(log.contains("system_bytes="))
        XCTAssertTrue(log.contains("mixed_bytes="))
        XCTAssertTrue(log.contains("mic_frames="))
        XCTAssertTrue(log.contains("system_frames="))
        XCTAssertTrue(log.contains("mic_chunks_enqueued="))
        XCTAssertTrue(log.contains("system_chunks_enqueued="))
        XCTAssertTrue(log.contains("mic_chunks_low_signal_dropped=0"))
        XCTAssertTrue(log.contains("system_chunks_low_signal_dropped=0"))
        XCTAssertTrue(log.contains("interrupted_sources=none"))
        XCTAssertTrue(log.contains("capture_failed=false"))
        XCTAssertTrue(log.contains("meeting_echo_suppression_summary session=\(output.sessionID.uuidString)"))
        XCTAssertTrue(log.contains("processor=passthrough"))
        XCTAssertTrue(log.contains("loaded=true"))
        XCTAssertTrue(log.contains("current_delay_samples=0"))
        XCTAssertTrue(log.contains("delay_confidence=0.000"))
        XCTAssertTrue(log.contains("delay_estimate_count=0"))
        XCTAssertTrue(log.contains("rejected_delay_estimates=0"))
    }

    func testStopRecordingPersistsQualifyingSilentSystemTrackAsHealthy() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(
                sourceMode: .microphoneAndSystem
            )
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(copyFirstInputAsMix: true),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 480_016, sampleValue: 0.25)
        )
        let systemBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 480_016, sampleValue: 0)
        )
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
        await captureService.yield(.systemBuffer(systemBuffer, time))
        wallClock.advance(by: MeetingSystemAudioSignalVerdict.defaultMinimumWarningDurationSeconds)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.quality, .healthy)
        XCTAssertEqual(report.source(for: .microphone)?.status, .complete)
        XCTAssertEqual(report.source(for: .system)?.status, .silent)

        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)

        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        XCTAssertTrue(
            log.contains("meeting_system_audio_silent session=\(output.sessionID.uuidString)")
        )
        let healthLine = try XCTUnwrap(
            log.split(whereSeparator: \.isNewline)
                .last { $0.contains("meeting_recording_health session=\(output.sessionID.uuidString)") }
        )
        XCTAssertTrue(healthLine.contains("capture_quality=healthy"), String(healthLine))
        XCTAssertTrue(healthLine.contains("system_capture_status=silent"), String(healthLine))
        XCTAssertTrue(healthLine.contains("system_signal=silent"), String(healthLine))
    }

    func testStopRecordingInterruptedZeroSystemAudioDoesNotAlsoReportSilence() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneAndSystem)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )
        try await service.startRecording()
        let microphone = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 480_016, sampleValue: 0.25))
        let system = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 480_016, sampleValue: 0))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await captureService.yield(.microphoneBuffer(microphone, time))
        await captureService.yield(.systemBuffer(system, time))
        await captureService.yield(
            .sourceInterrupted(source: .system, error: .captureRuntimeFailure("system stream ended"))
        )
        // Zero-buffer ingest of ~10s of 48kHz audio can outlast the default
        // 1s wait on a loaded CI runner, so health still looks silent when
        // the interrupt event has not been applied yet.
        _ = try await waitForCaptureHealth(service, timeout: .seconds(5)) {
            $0.system.status == .interrupted
        }
        wallClock.advance(by: MeetingSystemAudioSignalVerdict.defaultMinimumWarningDurationSeconds)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.interruptedSources, [.system])
        XCTAssertEqual(report.source(for: .system)?.status, .interrupted)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)
        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        XCTAssertFalse(log.contains("meeting_system_audio_silent session=\(output.sessionID.uuidString)"))
    }

    func testStopRecordingRightChannelOnlySystemAudioIsNotSilent() async throws {
        try await assertStereoSystemCaptureStatus(left: 0, right: 0.25, expectedStatus: .complete)
    }

    func testStopRecordingInverseSystemAudioRetainsSignalAndIsNotSilent() async throws {
        try await assertStereoSystemCaptureStatus(left: 0.25, right: -0.25, expectedStatus: .complete)
    }

    func testStopRecordingPreservedPrePauseRightChannelSystemAudioIsNotSilent() async throws {
        try await assertStereoSystemCaptureStatus(
            left: 0,
            right: 0.25,
            expectedStatus: .complete,
            pauseBeforeDelivery: true
        )
    }

    private func assertStereoSystemCaptureStatus(
        left: Float,
        right: Float,
        expectedStatus: MeetingCaptureReport.SourceReport.Status,
        pauseBeforeDelivery: Bool = false
    ) async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneAndSystem)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )
        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 480_016, sampleValue: 0.25)
        )
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 2,
                interleaved: false
            )
        )
        let systemBuffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_440_000)
        )
        systemBuffer.frameLength = systemBuffer.frameCapacity
        let channels = try XCTUnwrap(systemBuffer.floatChannelData)
        channels[0].update(repeating: left, count: Int(systemBuffer.frameLength))
        channels[1].update(repeating: right, count: Int(systemBuffer.frameLength))
        wallClock.advance(by: MeetingSystemAudioSignalVerdict.defaultMinimumWarningDurationSeconds)
        if pauseBeforeDelivery {
            await service.pauseRecording()
        }
        // A pre-pause timestamp keeps already-captured audio even when its
        // delivery is delayed until after pause. It must still affect silence.
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
        await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
        await captureService.yield(.systemBuffer(systemBuffer, time))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.elapsedDurationMs, 30_000)
        XCTAssertEqual(report.source(for: .microphone)?.status, .complete)
        XCTAssertEqual(report.source(for: .system)?.status, expectedStatus)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)
    }

    func testStopRecordingReportsSevereCaptureCoverageShortfallAsPartial() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(
                sourceMode: .microphoneAndSystem,
                microphone: MeetingMicrophoneCaptureStartReport(
                    requestedMode: .raw,
                    effectiveMode: .raw
                )
            )
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(
            // AVAudioConverter consumes a 16-frame input prime when converting
            // this 16 kHz fixture to the writer's 48 kHz format. 16,016 input
            // frames therefore produce exactly 48,000 written frames (1s).
            makeMonoFloatBuffer(frameCount: 16_016, sampleValue: 0.25)
        )
        let systemBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_016, sampleValue: 0.25)
        )
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
        await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
        await captureService.yield(.systemBuffer(systemBuffer, time))
        wallClock.advance(by: 100)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let report = try XCTUnwrap(output.captureReport)
        // Canonical playback duration is probed from encoded AAC and can be
        // slightly shorter than its exact writer-frame duration on macOS 14.
        let playbackDuration = try await playableAudioDuration(at: output.mixedAudioURL)
        XCTAssertEqual(playbackDuration, 1, accuracy: 0.1)
        XCTAssertEqual(output.durationSeconds, playbackDuration, accuracy: 0.02)
        XCTAssertEqual(report.quality, .partial)
        XCTAssertEqual(report.elapsedDurationMs, 100_000)
        XCTAssertEqual(report.capturedDurationMs, 1_000)
        XCTAssertEqual(report.sources.map(\.source), [.microphone, .system])
        XCTAssertEqual(report.sources.map(\.writtenDurationMs), [1_000, 1_000])
        XCTAssertEqual(report.sources.map(\.status), [.coverageShortfall, .coverageShortfall])
        XCTAssertFalse(report.captureFailed)

        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        let healthLine = try XCTUnwrap(
            log.split(whereSeparator: \.isNewline)
                .last { $0.contains("meeting_recording_health session=\(output.sessionID.uuidString)") }
        )
        XCTAssertTrue(healthLine.contains("duration_s=100.000"), String(healthLine))
        XCTAssertTrue(healthLine.contains("captured_duration_s=1.000"), String(healthLine))
        XCTAssertTrue(healthLine.contains("capture_quality=partial"), String(healthLine))
        XCTAssertTrue(healthLine.contains("mic_coverage=0.010"), String(healthLine))
        XCTAssertTrue(healthLine.contains("system_coverage=0.010"), String(healthLine))
        XCTAssertTrue(healthLine.contains("mic_capture_status=coverage_shortfall"), String(healthLine))
        XCTAssertTrue(healthLine.contains("system_capture_status=coverage_shortfall"), String(healthLine))
        XCTAssertTrue(healthLine.contains("capture_failed=false"), String(healthLine))
    }

    func testCancelRecordingDeletesLockAndSessionFolder() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)

        await service.cancelRecording()

        XCTAssertEqual(lockStore.deletes, [folderURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testStopRecordingThrowsNoAudioCapturedWhenRecordedFilesHaveNoFrames() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient,
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let folderURL = try XCTUnwrap(lockStore.writes.first?.folderURL)

        let activeSessionID = await service.activeSessionID
        let sessionID = try XCTUnwrap(activeSessionID)
        do {
            _ = try await service.stopRecording()
            XCTFail("Expected stopRecording to throw noAudioCaptured")
        } catch let error as MeetingAudioError {
            guard case .noAudioCaptured = error else {
                XCTFail("Expected noAudioCaptured, got \(error.localizedDescription)")
                return
            }
        }
        XCTAssertEqual(lockStore.deletes, [folderURL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
        let diagnostics = await service.captureDiagnostics(for: sessionID)
        XCTAssertEqual(diagnostics?.captureStartCompleted, true)
        XCTAssertEqual(diagnostics?.microphoneFrames, 0)
        XCTAssertEqual(diagnostics?.systemFrames, 0)
        XCTAssertGreaterThanOrEqual(diagnostics?.elapsedSeconds ?? -1, 0)
        try await service.startRecording()
        let staleDiagnostics = await service.captureDiagnostics(for: sessionID)
        XCTAssertNil(staleDiagnostics)
        await service.cancelRecording()
    }

    func testRuntimeCaptureErrorTransitionsCaptureModeToStopped() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()
        await captureService.yield(.error(.captureRuntimeFailure("simulated runtime failure")))
        try await Task.sleep(for: .milliseconds(50))

        let mode = await service.captureMode
        XCTAssertEqual(mode, .stopped)

        await service.cancelRecording()
    }

    func testRuntimeCaptureErrorAfterFramesPersistsCaptureFailedReportOnStop() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
            )
        )
        await captureService.yield(
            .error(.captureRuntimeFailure("simulated runtime failure after captured frames"))
        )
        try await waitForCaptureMode(service) { $0 == .stopped }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.quality, .partial)
        XCTAssertTrue(report.captureFailed)
        XCTAssertEqual(report.source(for: .microphone)?.status, .captureFailed)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)
    }

    func testCaptureFailureSignalYieldsOnceForRuntimeError() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        let stream = await service.captureFailureSignalForCurrentSession()
        let signalTask = Task { await collectCaptureFailureSignals(from: stream) }

        await captureService.yield(.error(.captureRuntimeFailure("simulated runtime failure")))

        let signals = try await value(
            of: signalTask,
            timeoutMessage: "Timed out waiting for capture-failure signal"
        )
        XCTAssertEqual(signals.count, 1)

        await service.cancelRecording()
    }

    func testCaptureFailureSignalYieldsToLateObserverForFailedSession() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(.error(.captureRuntimeFailure("simulated runtime failure")))
        try await waitForCaptureMode(service) { $0 == .stopped }

        let stream = await service.captureFailureSignalForCurrentSession()
        let signalTask = Task { await collectCaptureFailureSignals(from: stream) }
        let signals = try await value(
            of: signalTask,
            timeoutMessage: "Timed out waiting for late capture-failure signal"
        )
        XCTAssertEqual(signals.count, 1)

        await service.cancelRecording()
    }

    func testDuplicateCaptureFailuresEmitOneSignal() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        let stream = await service.captureFailureSignalForCurrentSession()
        let signalTask = Task { await collectCaptureFailureSignals(from: stream) }

        await captureService.yield(.error(.captureRuntimeFailure("first runtime failure")))
        await captureService.yield(.error(.captureRuntimeFailure("duplicate runtime failure")))

        let signals = try await value(
            of: signalTask,
            timeoutMessage: "Timed out waiting for duplicate capture-failure signal"
        )
        let stopCallCount = await captureService.stopCallCount
        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(stopCallCount, 1)

        await service.cancelRecording()
    }

    func testSystemSourceInterruptionKeepsMicrophoneRecordingAlive() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let firstSystemHostTime = AVAudioTime.hostTime(forSeconds: 100.0)
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: firstSystemHostTime)
            ))
        try await waitForSystemLevel(service) { $0 > 0 }

        await captureService.yield(
            .sourceInterrupted(
                source: .system,
                error: .captureRuntimeFailure(
                    "system audio stream stopped: Failed to find any displays or windows to capture")
            ))
        try await waitForSystemLevel(service) { $0 == 0 }

        let modeAfterSystemInterruption = await service.captureMode
        let stopCallCountBeforeManualStop = await captureService.stopCallCount
        XCTAssertEqual(modeAfterSystemInterruption, .full)
        XCTAssertEqual(stopCallCountBeforeManualStop, 0)

        let lateSystemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.75))
        await captureService.yield(
            .systemBuffer(
                lateSystemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 102.0))
            ))

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertNotNil(output.sourceAlignment.system)
        XCTAssertEqual(output.sourceAlignment.system?.lastHostTime, firstSystemHostTime)
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.quality, .partial)
        XCTAssertEqual(report.interruptedSources, [.system])
        XCTAssertEqual(report.source(for: .system)?.status, .interrupted)
        XCTAssertFalse(report.captureFailed)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)
    }

    func testMicrophoneSourceInterruptionKeepsSystemRecordingAlive() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()

        let firstMicrophoneHostTime = AVAudioTime.hostTime(forSeconds: 100.0)
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: firstMicrophoneHostTime)
            ))

        await captureService.yield(
            .sourceInterrupted(
                source: .microphone,
                error: .captureRuntimeFailure("shared microphone engine stopped unexpectedly")
            ))

        let health = try await waitForCaptureHealth(service) {
            $0.microphone.status == .interrupted
        }
        let captureMode = await service.captureMode
        let stopCallCount = await captureService.stopCallCount
        let canMuteMicrophone = await service.canMuteMicrophone
        XCTAssertEqual(health.microphone.label, "Mic interrupted")
        XCTAssertEqual(captureMode, .full)
        XCTAssertEqual(stopCallCount, 0)
        XCTAssertFalse(canMuteMicrophone)

        let lateMicrophoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.75)
        )
        await captureService.yield(
            .microphoneBuffer(
                lateMicrophoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 102.0))
            ))

        let systemBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5)
        )
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(output.sourceAlignment.microphone?.lastHostTime, firstMicrophoneHostTime)
        XCTAssertNotNil(output.sourceAlignment.system)
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.quality, .partial)
        XCTAssertEqual(report.interruptedSources, [.microphone])
        XCTAssertFalse(report.captureFailed)
    }

    func testAllSelectedSourceInterruptionsFailCaptureAndPreserveDurableHistory() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording(sourceMode: .microphoneAndSystem)
        let failureStream = await service.captureFailureSignalForCurrentSession()
        let failureTask = Task { await collectCaptureFailureSignals(from: failureStream) }
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25)
        )
        let systemBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.5)
        )
        let firstHostTime = AVAudioTime.hostTime(forSeconds: 100)
        await captureService.yield(
            .microphoneBuffer(microphoneBuffer, AVAudioTime(hostTime: firstHostTime))
        )
        await captureService.yield(
            .systemBuffer(systemBuffer, AVAudioTime(hostTime: firstHostTime))
        )
        _ = try await waitForCaptureHealth(service) {
            $0.microphone.lastBufferAt != nil && $0.system.lastBufferAt != nil
        }

        await captureService.yield(
            .sourceInterrupted(
                source: .system,
                error: .captureRuntimeFailure("system recovery exhausted")
            )
        )
        let afterFirstInterruption = try await waitForCaptureHealth(service) {
            $0.system.status == .interrupted
        }
        let captureModeAfterFirstInterruption = await service.captureMode
        let stopCallCountAfterFirstInterruption = await captureService.stopCallCount
        XCTAssertEqual(afterFirstInterruption.microphone.status, .live)
        XCTAssertEqual(captureModeAfterFirstInterruption, .full)
        XCTAssertEqual(stopCallCountAfterFirstInterruption, 0)

        await captureService.yield(
            .sourceInterrupted(
                source: .microphone,
                error: .captureRuntimeFailure("microphone recovery exhausted")
            )
        )
        try await waitForCaptureMode(service) { $0 == .stopped }
        let terminalCaptureMode = await service.captureMode
        if terminalCaptureMode != .stopped {
            failureTask.cancel()
        }
        let failureSignals = await failureTask.value
        try await waitForCaptureStop(captureService)

        let terminalStopCallCount = await captureService.stopCallCount
        XCTAssertEqual(failureSignals.count, 1)
        XCTAssertEqual(terminalCaptureMode, .stopped)
        XCTAssertEqual(terminalStopCallCount, 1)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.quality, .partial)
        XCTAssertEqual(report.interruptedSources, [.microphone, .system])
        XCTAssertTrue(report.captureFailed)
        XCTAssertEqual(report.source(for: .microphone)?.status, .interrupted)
        XCTAssertEqual(report.source(for: .system)?.status, .interrupted)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.captureReport, report)
    }

    func testCaptureHealthReportsMicrophoneAndSystemLiveAfterBuffers() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.1))
            ))

        let health = try await waitForCaptureHealth(service) {
            $0.microphone.status == .live && $0.system.status == .live
        }
        XCTAssertEqual(health.sourceMode, .microphoneAndSystem)
        XCTAssertFalse(health.isDegraded)
        XCTAssertNil(health.primaryMessage)
        XCTAssertGreaterThan(health.microphone.level, 0)
        XCTAssertGreaterThan(health.system.level, 0)
        XCTAssertNotNil(health.microphone.lastBufferAt)
        XCTAssertNotNil(health.system.lastBufferAt)

        await service.cancelRecording()
    }

    func testCaptureHealthRecoversSilentSourcesOnRealisticSpeechLevelBuffers() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                PassthroughMicConditioner()
            }
        )

        try await service.startRecording()
        let quietMicrophoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.0005))
        let quietSystemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.0005))
        await captureService.yield(
            .microphoneBuffer(
                quietMicrophoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                quietSystemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.1))
            ))

        let silentHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .silent && $0.system.status == .silent
        }
        XCTAssertLessThan(silentHealth.microphone.level, AudioCaptureHealth.silentInputMaximumLevel)
        XCTAssertLessThan(silentHealth.system.level, AudioCaptureHealth.silentInputMaximumLevel)

        let speechMicrophoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.005))
        let speechSystemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.005))
        await captureService.yield(
            .microphoneBuffer(
                speechMicrophoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.0))
            ))
        await captureService.yield(
            .systemBuffer(
                speechSystemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.1))
            ))

        let recoveredHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .live && $0.system.status == .live
        }
        XCTAssertGreaterThanOrEqual(recoveredHealth.microphone.level, AudioCaptureHealth.silentInputMaximumLevel)
        XCTAssertGreaterThanOrEqual(recoveredHealth.system.level, AudioCaptureHealth.silentInputMaximumLevel)
        XCTAssertNil(recoveredHealth.primaryMessage)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksSystemNotSelectedForMicrophoneOnly() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(
                sourceMode: .microphoneOnly,
                microphone: MeetingMicrophoneCaptureStartReport(requestedMode: .raw, effectiveMode: .raw)
            )
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording(sourceMode: .microphoneOnly)

        let health = await service.captureHealth
        XCTAssertEqual(health.sourceMode, .microphoneOnly)
        XCTAssertEqual(health.system.status, .notSelected)
        XCTAssertEqual(health.system.label, "System not recorded")
        XCTAssertEqual(health.system.recoveryAction, .changeSourceMode)
        XCTAssertFalse(health.system.status.isDegraded)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksMicrophoneNotSelectedForSystemOnly() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording(sourceMode: .systemOnly)

        let health = await service.captureHealth
        XCTAssertEqual(health.sourceMode, .systemOnly)
        XCTAssertEqual(health.microphone.status, .notSelected)
        XCTAssertEqual(health.microphone.label, "Mic not recorded")
        XCTAssertEqual(health.microphone.recoveryAction, .changeSourceMode)
        XCTAssertFalse(health.microphone.status.isDegraded)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksUserMutedMicrophone() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        let muteState = await service.setMicrophoneMuted(true)

        let health = await service.captureHealth
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: true, canMute: true))
        XCTAssertEqual(health.microphone.status, .muted)
        XCTAssertEqual(health.microphone.label, "Mic muted")
        XCTAssertEqual(health.microphone.recoveryAction, .unmuteMicrophone)
        XCTAssertTrue(health.isDegraded)
        XCTAssertEqual(health.primaryMessage, "Mic muted")

        await service.cancelRecording()
    }

    func testCaptureHealthMarksSystemInterruption() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(
            .sourceInterrupted(
                source: .system,
                error: .captureRuntimeFailure("simulated system stream interruption")
            ))

        let health = try await waitForCaptureHealth(service) {
            $0.system.status == .interrupted
        }
        XCTAssertEqual(health.system.label, "System audio interrupted")
        XCTAssertEqual(health.system.recoveryAction, .restartRecording)
        XCTAssertEqual(health.primaryMessage, "System audio interrupted")
        let captureMode = await service.captureMode
        XCTAssertEqual(captureMode, .full)

        await service.cancelRecording()
    }

    func testCaptureHealthShowsSystemRecoveryUntilReplacementIsLive() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(
            .sourceRecoveryStarted(
                source: .system,
                error: .systemAudioStalled(.bufferGap(seconds: 5))
            ))

        let recovering = try await waitForCaptureHealth(service) {
            $0.system.status == .recovering
        }
        XCTAssertEqual(recovering.system.label, "System audio reconnecting")
        XCTAssertEqual(recovering.primaryActionableSource?.status, .recovering)

        await captureService.yield(.sourceRecovered(source: .system))
        let recovered = try await waitForCaptureHealth(service) {
            $0.system.status != .recovering
        }
        XCTAssertNotEqual(recovered.system.status, .interrupted)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksStartedSystemWithoutBuffersStalledAfterGraceAndRecoversOnFirstBuffer() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                PassthroughMicConditioner()
            },
            wallClockNow: {
                wallClock.now
            }
        )

        try await service.startRecording(sourceMode: .systemOnly)
        wallClock.advance(by: 11)
        await service.pauseRecording()
        wallClock.advance(by: 5)

        let pausedHealth = await service.captureHealth
        XCTAssertEqual(pausedHealth.system.status, .starting)

        await service.resumeRecording()
        wallClock.advance(by: 1.1)

        let stalledHealth = await service.captureHealth
        XCTAssertEqual(stalledHealth.system.status, .stalled)
        XCTAssertEqual(stalledHealth.system.label, "System may be stalled")
        XCTAssertEqual(stalledHealth.system.recoveryAction, .restartRecording)
        XCTAssertNil(stalledHealth.system.lastBufferAt)
        XCTAssertEqual(stalledHealth.primaryMessage, "System may be stalled")

        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let recoveredHealth = try await waitForCaptureHealth(service) {
            $0.system.status == .live
        }
        XCTAssertEqual(recoveredHealth.system.label, "System live")
        XCTAssertNil(recoveredHealth.primaryMessage)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksMicOnlyStartedWithoutBuffersStalledAfterGraceAndRecoversOnFirstBuffer() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(
                sourceMode: .microphoneOnly,
                microphone: MeetingMicrophoneCaptureStartReport(requestedMode: .raw, effectiveMode: .raw)
            )
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                PassthroughMicConditioner()
            },
            wallClockNow: {
                wallClock.now
            }
        )

        try await service.startRecording(sourceMode: .microphoneOnly)
        wallClock.advance(by: 12.1)

        let stalledHealth = await service.captureHealth
        XCTAssertEqual(stalledHealth.microphone.status, .stalled)
        XCTAssertEqual(stalledHealth.microphone.label, "Mic may be stalled")
        XCTAssertEqual(stalledHealth.microphone.recoveryAction, .checkMicrophoneInput)
        XCTAssertNil(stalledHealth.microphone.lastBufferAt)
        XCTAssertEqual(stalledHealth.primaryMessage, "Mic may be stalled")

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let recoveredHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .live
        }
        XCTAssertEqual(recoveredHealth.microphone.label, "Mic live")
        XCTAssertNil(recoveredHealth.primaryMessage)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksBothSourcesStalledWhenBuffersStopAfterBeingLive() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                PassthroughMicConditioner()
            },
            wallClockNow: {
                wallClock.now
            }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        _ = try await waitForCaptureHealth(service) {
            $0.microphone.status == .live && $0.system.status == .live
        }
        wallClock.advance(by: 5.1)

        let stalledHealth = await service.captureHealth
        XCTAssertEqual(stalledHealth.microphone.status, .stalled)
        XCTAssertEqual(stalledHealth.microphone.recoveryAction, .checkMicrophoneInput)
        XCTAssertEqual(stalledHealth.system.status, .stalled)
        XCTAssertEqual(stalledHealth.system.recoveryAction, .restartRecording)

        await service.cancelRecording()
    }

    func testCaptureHealthExcludesPausedTimeFromPostBufferStallAndRecoversOnFreshBuffer() async throws {
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let hostClock = MeetingTestAudioHostClock(seconds: 100)
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                PassthroughMicConditioner()
            },
            wallClockNow: {
                wallClock.now
            },
            audioHostTimeNow: {
                hostClock.now
            }
        )

        try await service.startRecording(sourceMode: .systemOnly)
        let firstBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .systemBuffer(
                firstBuffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        _ = try await waitForCaptureHealth(service) {
            $0.system.status == .live
        }

        await service.pauseRecording()
        wallClock.advance(by: 30)
        hostClock.advance(by: 30)
        let pausedHealth = await service.captureHealth
        XCTAssertNotEqual(pausedHealth.system.status, .stalled)

        await service.resumeRecording()
        wallClock.advance(by: 4.9)
        hostClock.advance(by: 4.9)
        let withinGapHealth = await service.captureHealth
        XCTAssertNotEqual(withinGapHealth.system.status, .stalled)

        wallClock.advance(by: 0.2)
        hostClock.advance(by: 0.2)
        let stalledHealth = await service.captureHealth
        XCTAssertEqual(stalledHealth.system.status, .stalled)

        let freshBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .systemBuffer(
                freshBuffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        let recoveredHealth = try await waitForCaptureHealth(service) {
            $0.system.status == .live
        }
        XCTAssertEqual(recoveredHealth.system.label, "System live")

        await service.cancelRecording()
    }

    func testCaptureHealthMarksMicStallAndRecovery() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(.microphoneHealth(.stallSuspected(signature: .micSilent, elapsedMs: 3_000)))

        let stalledHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .stalled
        }
        XCTAssertEqual(stalledHealth.microphone.label, "Mic may be stalled")
        XCTAssertEqual(stalledHealth.microphone.recoveryAction, .checkMicrophoneInput)
        XCTAssertEqual(stalledHealth.primaryMessage, "Mic may be stalled")

        await captureService.yield(.microphoneHealth(.recovered))
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.0))
            ))

        let recoveredHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .live
        }
        XCTAssertEqual(recoveredHealth.microphone.label, "Mic live")
        XCTAssertNil(recoveredHealth.primaryMessage)

        await service.cancelRecording()
    }

    func testCaptureHealthMarksStartedMicWithoutBuffersStalledAfterMonitorEvent() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(.microphoneHealth(.stallSuspected(signature: .micMissing, elapsedMs: 3_000)))

        let health = try await waitForCaptureHealth(service) {
            $0.microphone.status == .stalled
        }
        XCTAssertEqual(health.microphone.label, "Mic may be stalled")
        XCTAssertEqual(health.microphone.recoveryAction, .checkMicrophoneInput)
        XCTAssertNil(health.microphone.lastBufferAt)
        XCTAssertEqual(health.primaryMessage, "Mic may be stalled")

        await service.cancelRecording()
    }

    func testCaptureHealthShowsMutedDuringActiveMicStallAndStalledAfterUnmute() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        await captureService.yield(.microphoneHealth(.stallSuspected(signature: .micSilent, elapsedMs: 3_000)))
        _ = try await waitForCaptureHealth(service) {
            $0.microphone.status == .stalled
        }

        let muteState = await service.setMicrophoneMuted(true)
        let mutedHealth = await service.captureHealth
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: true, canMute: true))
        XCTAssertEqual(mutedHealth.microphone.status, .muted)
        XCTAssertEqual(mutedHealth.microphone.label, "Mic muted")
        XCTAssertEqual(mutedHealth.microphone.recoveryAction, .unmuteMicrophone)
        XCTAssertEqual(mutedHealth.primaryMessage, "Mic muted")

        let unmuteState = await service.setMicrophoneMuted(false)
        let unmutedHealth = try await waitForCaptureHealth(service) {
            $0.microphone.status == .stalled
        }
        XCTAssertEqual(unmuteState, MeetingMicrophoneMuteState(isMuted: false, canMute: true))
        XCTAssertEqual(unmutedHealth.microphone.label, "Mic may be stalled")
        XCTAssertEqual(unmutedHealth.microphone.recoveryAction, .checkMicrophoneInput)
        XCTAssertEqual(unmutedHealth.primaryMessage, "Mic may be stalled")

        await service.cancelRecording()
    }

    func testStopRecordingPreservesCrossStreamHostTimeOffsetsInSourceAlignment() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = SequencedMeetingSTTClient(results: [
            STTResult(
                text: "mic",
                words: [
                    TimestampedWord(word: "mic", startMs: 0, endMs: 120, confidence: 0.9)
                ]),
            STTResult(
                text: "sys",
                words: [
                    TimestampedWord(word: "sys", startMs: 0, endMs: 120, confidence: 0.9)
                ]),
            STTResult(text: "", words: []),
            STTResult(text: "", words: []),
        ])
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))

        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.150))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let microphone = try XCTUnwrap(output.sourceAlignment.microphone)
        let system = try XCTUnwrap(output.sourceAlignment.system)
        XCTAssertLessThanOrEqual(abs(microphone.startOffsetMs - 0), 10)
        XCTAssertLessThanOrEqual(abs(system.startOffsetMs - 150), 20)
        XCTAssertGreaterThan(microphone.writtenFrameCount, 0)
        XCTAssertGreaterThan(system.writtenFrameCount, 0)

        let metadataURL = MeetingRecordingMetadataStore.metadataURL(for: output.folderURL)
        let metadataData = try Data(contentsOf: metadataURL)
        let metadata = try JSONDecoder().decode(MeetingRecordingMetadata.self, from: metadataData)
        XCTAssertEqual(metadata.sourceAlignment, output.sourceAlignment)
    }

    func testStopRecordingCancelsPendingLiveChunksInsteadOfWaitingForThem() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = SleepingMeetingSTTClient(liveChunkDelay: .seconds(1))
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForLiveChunkTranscriptionStart(sttClient)

        let startedAt = ContinuousClock.now
        let output = try await service.stopRecording()
        let elapsed = startedAt.duration(to: .now)
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertLessThan(elapsed, .milliseconds(500))
        XCTAssertNotNil(output.sourceAlignment.microphone)
    }

    func testStopRecordingKeepsSourceAlignmentWhenPendingChunksTimeOut() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = PrefixScriptedMeetingSTTClient(
            microphoneSteps: [
                .result(
                    STTResult(
                        text: "mic",
                        words: [
                            TimestampedWord(word: "mic", startMs: 0, endMs: 120, confidence: 0.9)
                        ])
                )
            ],
            systemSteps: [
                .result(
                    STTResult(
                        text: "sys",
                        words: [
                            TimestampedWord(word: "sys", startMs: 0, endMs: 120, confidence: 0.9)
                        ]),
                    delay: .seconds(1)
                )
            ]
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))

        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.150))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertNotNil(output.sourceAlignment.system)
    }

    func testBackpressureDropMarksNextTranscriptUpdateAsLagging() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = PrefixScriptedMeetingSTTClient(
            microphoneSteps: [
                .result(
                    STTResult(
                        text: "first",
                        words: [
                            TimestampedWord(word: "first", startMs: 0, endMs: 120, confidence: 0.9)
                        ]),
                    delay: .milliseconds(600)
                ),
                .dropBackpressure,
            ]
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        let updates = await service.transcriptUpdates
        let nextUpdate = Task {
            var iterator = updates.makeAsyncIterator()
            return await iterator.next()
        }

        try await service.startRecording()

        let firstBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let secondBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 64_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                firstBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .microphoneBuffer(
                secondBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 104.0))
            ))

        let maybeUpdate = await nextUpdate.value
        let update = try XCTUnwrap(maybeUpdate)
        XCTAssertTrue(update.isTranscriptionLagging)
        XCTAssertEqual(update.words.map(\.word), ["first"])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertNotNil(output.sourceAlignment.microphone)
    }

    func testPreviewBacklogDoesNotBlockCaptureAndMarksLivePreviewLagging() async throws {
        let hold = PreviewIngestHold()
        defer { hold.release() }
        let frames = 100
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            previewIngressMaxRetainedBytes: frames * MemoryLayout<Float>.stride,
            previewIngestDelay: { await hold.enterAndWait() }
        )
        let updates = await service.transcriptUpdates
        let nextUpdate = Task {
            var iterator = updates.makeAsyncIterator()
            return await iterator.next()
        }

        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: frames, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100)))
        )
        await hold.waitUntilEntered()
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101)))
        )
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 102)))
        )

        let update = try await containmentBeforeDeadline { await nextUpdate.value }
        let laggingUpdate = try XCTUnwrap(update)
        XCTAssertTrue(laggingUpdate.isTranscriptionLagging)
        XCTAssertEqual(hold.enteredCount, 1)

        hold.release()
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        // 16 kHz input is stored at 48 kHz, so each buffer contributes 3× its frames.
        XCTAssertEqual(Double(output.sourceAlignment.microphone?.writtenFrameCount ?? 0), 900, accuracy: 50)
    }

    func testCancelDiscardsQueuedPreviewInsteadOfReplayingIt() async throws {
        let hold = PreviewIngestHold()
        defer { hold.release() }
        let frames = 100
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            previewIngressMaxRetainedBytes: frames * MemoryLayout<Float>.stride,
            previewIngestDelay: { await hold.enterAndWait() }
        )

        try await service.startRecording()
        let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: frames, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100)))
        )
        await hold.waitUntilEntered()
        await captureService.yield(
            .microphoneBuffer(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101)))
        )
        try await containmentBeforeDeadline {
            while await service.previewIngressRetainedBytes() == 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let cancel = Task { await service.cancelRecording() }
        try await containmentBeforeDeadline {
            while await service.previewIngressRetainedBytes() > 0 {
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        XCTAssertEqual(hold.enteredCount, 1, "cancel must not start preview ingest for the queued batch")
        hold.release()
        try await containmentBeforeDeadline { await cancel.value }
        XCTAssertEqual(hold.enteredCount, 1)
    }

    func testLivePreviewEmitsTextOnlyChunkResults() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = PrefixScriptedMeetingSTTClient(
            microphoneSteps: [
                .result(STTResult(text: "hello unified preview", words: []))
            ]
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        let updates = await service.transcriptUpdates
        let nextUpdate = Task {
            var iterator = updates.makeAsyncIterator()
            return await iterator.next()
        }

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let maybeUpdate = await nextUpdate.value
        let update = try XCTUnwrap(maybeUpdate)
        XCTAssertEqual(update.words.map(\.word), ["hello", "unified", "preview"])
        XCTAssertEqual(update.speakers, [SpeakerInfo(id: "microphone", label: "Me")])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertNotNil(output.sourceAlignment.microphone)
    }

    func testCohereMeetingDoesNotRouteLivePreviewChunks() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = LeasingMeetingSTTClient(
            selection: SpeechEngineSelection(engine: .cohere, language: "ja")
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await Task.sleep(for: .milliseconds(100))

        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertEqual(output.speechEngine, SpeechEngineSelection(engine: .cohere, language: "ja"))
    }

    func testDisabledLiveTranscriptionPreservesSourceAudioAndFinalRoute() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let liveSelection = SpeechEngineSelection(engine: .parakeet)
        let finalSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
        let sttClient = LeasingMeetingSTTClient(selection: liveSelection)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: lockStore,
            finalSpeechEngineSelection: { finalSelection },
            isLiveTranscriptionEnabled: { false },
            micConditionerFactory: { PassthroughMicConditioner() }
        )

        try await service.startRecording()

        let activePlan = await service.activeMeetingSpeechPlan
        XCTAssertEqual(activePlan, MeetingSpeechPlan(preview: nil, final: finalSelection))
        let activeLeaseCountAfterStart = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterStart, 1)
        XCTAssertEqual(lockStore.writes.first?.file.speechEngine, finalSelection)

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
        await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
        await captureService.yield(.systemBuffer(systemBuffer, time))

        // Stop drains every captured buffer before the no-preview assertion.
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [])
        let activeLeaseCountAfterStop = await sttClient.activeLeaseCount
        XCTAssertEqual(activeLeaseCountAfterStop, 0)

        let microphoneDuration = try await playableAudioDuration(at: output.microphoneAudioURL)
        let systemDuration = try await playableAudioDuration(at: output.systemAudioURL)
        XCTAssertEqual(microphoneDuration, 5, accuracy: 0.1)
        XCTAssertEqual(systemDuration, 5, accuracy: 0.1)
        XCTAssertGreaterThan(output.sourceAlignment.microphone?.writtenFrameCount ?? 0, 0)
        XCTAssertGreaterThan(output.sourceAlignment.system?.writtenFrameCount ?? 0, 0)
        XCTAssertEqual(output.speechEngine, finalSelection)
        XCTAssertTrue(output.speechEngineWasCaptured)
        XCTAssertNil(output.previewSpeechEngine)

        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.speechEngine, finalSelection)
        XCTAssertTrue(metadata.speechEngineWasCaptured)
        XCTAssertNil(metadata.previewSpeechEngine)
        XCTAssertEqual(lockStore.writes.last?.file.speechEngine, finalSelection)
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)
    }

    func testLiveTranscriptionPreferenceChangesApplyToNextRecording() async throws {
        for initiallyEnabled in [false, true] {
            let captureService = MockMeetingAudioCaptureService()
            let liveSelection = SpeechEngineSelection(engine: .parakeet)
            let finalSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
            let sttClient = LeasingMeetingSTTClient(selection: liveSelection)
            let preference = MeetingLiveTranscriptionPreferenceBox(initiallyEnabled)
            let service = MeetingRecordingService(
                audioCaptureService: captureService,
                audioConverter: MockMeetingAudioFileConverter(),
                sttTranscriber: sttClient,
                lockFileStore: RecordingLockFileStore(),
                finalSpeechEngineSelection: { finalSelection },
                isLiveTranscriptionEnabled: { preference.value },
                micConditionerFactory: { PassthroughMicConditioner() }
            )

            try await service.startRecording()
            preference.value = !initiallyEnabled
            let firstPlan = await service.activeMeetingSpeechPlan
            XCTAssertEqual(
                firstPlan,
                MeetingSpeechPlan(preview: initiallyEnabled ? liveSelection : nil, final: finalSelection)
            )

            let buffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            await captureService.yield(.microphoneBuffer(buffer, time))
            if initiallyEnabled {
                try await waitForRoutedLiveChunkSelection(sttClient)
            }

            let firstOutput = try await service.stopRecording()
            defer { try? FileManager.default.removeItem(at: firstOutput.folderURL) }
            let firstRoutedSelections = await sttClient.routedSelections
            XCTAssertEqual(firstRoutedSelections, initiallyEnabled ? [liveSelection] : [])
            XCTAssertEqual(firstOutput.previewSpeechEngine, initiallyEnabled ? liveSelection : nil)
            XCTAssertEqual(firstOutput.speechEngine, finalSelection)
            let activeLeaseCountAfterFirstStop = await sttClient.activeLeaseCount
            XCTAssertEqual(activeLeaseCountAfterFirstStop, 0)

            try await service.startRecording()
            let secondPlan = await service.activeMeetingSpeechPlan
            XCTAssertEqual(
                secondPlan,
                MeetingSpeechPlan(preview: initiallyEnabled ? nil : liveSelection, final: finalSelection)
            )
            await captureService.yield(.microphoneBuffer(buffer, time))
            if !initiallyEnabled {
                try await waitForRoutedLiveChunkSelection(sttClient)
            }

            let secondOutput = try await service.stopRecording()
            defer { try? FileManager.default.removeItem(at: secondOutput.folderURL) }
            let allRoutedSelections = await sttClient.routedSelections
            XCTAssertEqual(allRoutedSelections, [liveSelection])
            XCTAssertEqual(secondOutput.previewSpeechEngine, initiallyEnabled ? nil : liveSelection)
            XCTAssertEqual(secondOutput.speechEngine, finalSelection)
            let activeLeaseCountAfterSecondStop = await sttClient.activeLeaseCount
            XCTAssertEqual(activeLeaseCountAfterSecondStop, 0)
        }
    }

    func testMeetingLivePreviewDryRunUsesInjectedCapabilitiesForNextVariant() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = LeasingMeetingSTTClient(
            selection: SpeechEngineSelection(engine: .cohere, language: "ja"),
            capabilities: Self.dryRunNextVariantCapabilities(base: .cohere(.march2026))
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForRoutedLiveChunkSelection(sttClient)

        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [SpeechEngineSelection(engine: .cohere, language: "ja")])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertEqual(output.speechEngine, SpeechEngineSelection(engine: .cohere, language: "ja"))
    }

    func testMeetingLivePreviewRoutesUnifiedWhenLeaseCapabilitiesProvideTimestamps() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = LeasingMeetingSTTClient(
            selection: SpeechEngineSelection(engine: .parakeet),
            capabilities: SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForRoutedLiveChunkSelection(sttClient)

        let routedSelections = await sttClient.routedSelections
        XCTAssertEqual(routedSelections, [SpeechEngineSelection(engine: .parakeet)])

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertEqual(output.speechEngine, SpeechEngineSelection(engine: .parakeet))
    }

    func testStaleChunkFailureFromPreviousSessionDoesNotPoisonNextSession() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = PathScriptedMeetingSTTClient(responses: [
            "microphone-100000-105000": .failure(message: "late failure", delay: .milliseconds(300)),
            "microphone-200000-205000": .result(
                STTResult(
                    text: "fresh",
                    words: [
                        TimestampedWord(word: "fresh", startMs: 0, endMs: 160, confidence: 0.9)
                    ])),
        ])
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let firstBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                firstBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let firstOutput = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: firstOutput.folderURL) }
        XCTAssertNotNil(firstOutput.sourceAlignment.microphone)

        try await service.startRecording()

        let secondBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                secondBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 200.0))
            ))
        try await Task.sleep(for: .milliseconds(350))

        let secondOutput = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: secondOutput.folderURL) }

        let microphone = try XCTUnwrap(secondOutput.sourceAlignment.microphone)
        XCTAssertGreaterThan(microphone.writtenFrameCount, 0)
    }

    func testSuppressesMicrophoneChunksWhenRecentSystemAudioDominates() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.6))
        let micBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.005))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .microphoneBuffer(
                micBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.1))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let counts = await sttClient.callCounts
        XCTAssertEqual(counts.microphone, 0)
        XCTAssertGreaterThanOrEqual(counts.system, 1)
    }

    func testKeepsMicrophoneChunksWhenSystemAudioIsNotDominant() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        let micBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .microphoneBuffer(
                micBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.1))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let counts = await sttClient.callCounts
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)
    }

    func testKeepsMicrophoneChunksWhenNoSystemAudioPresent() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let micBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                micBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let counts = await sttClient.callCounts
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)
        XCTAssertEqual(counts.system, 0)
    }

    func testLivePreviewUsesConditionedMicrophoneSamplesForSignalGate() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient,
            micConditionerFactory: {
                ZeroingMicConditioner()
            }
        )

        try await service.startRecording()

        let micBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                micBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let counts = await sttClient.callCounts
        XCTAssertEqual(
            counts.microphone,
            0,
            "live mic STT should see conditioned mic samples; the zeroed cleaned stream must be dropped as low signal"
        )
        XCTAssertNotNil(output.sourceAlignment.microphone, "raw mic source audio should still be retained")
    }

    func testStopRecordingWritesEchoSuppressionDiagnosticsForInjectedConditioner() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                ZeroingMicConditioner()
            }
        )

        try await service.startRecording()
        let micBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                micBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let log = try String(contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(), encoding: .utf8)
        XCTAssertTrue(log.contains("meeting_echo_suppression_summary session=\(output.sessionID.uuidString)"))
        XCTAssertTrue(log.contains("processor=zeroing-test"))
        XCTAssertTrue(log.contains("processed_frames=1"))
        XCTAssertTrue(log.contains("missing_reference_frames=1"))
        XCTAssertTrue(log.contains("current_delay_samples=12"))
        XCTAssertTrue(log.contains("delay_confidence=0.750"))
        XCTAssertTrue(log.contains("delay_estimate_count=2"))
        XCTAssertTrue(log.contains("rejected_delay_estimates=1"))
    }

    func testSystemOnlyCaptureProducesSystemSourceOnly() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let audioConverter = RecordingMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording(sourceMode: .systemOnly)

        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForMeetingSTTCall(sttClient) { $0.system >= 1 }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNil(output.sourceAlignment.microphone)
        XCTAssertNotNil(output.sourceAlignment.system)
        XCTAssertTrue(audioConverter.capturedMixedInputs().isEmpty)

        let requestedSourceModes = await captureService.requestedSourceModes
        XCTAssertEqual(requestedSourceModes, [.systemOnly])
        let counts = await sttClient.callCounts
        XCTAssertEqual(counts.microphone, 0)
        XCTAssertGreaterThanOrEqual(counts.system, 1)
    }

    func testMicrophoneOnlyCaptureProducesMicrophoneSourceOnly() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneOnly)
        )
        let audioConverter = RecordingMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording(sourceMode: .microphoneOnly)

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        try await waitForMeetingSTTCall(sttClient) { $0.microphone >= 1 }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertNil(output.sourceAlignment.system)
        XCTAssertTrue(audioConverter.capturedMixedInputs().isEmpty)

        let requestedSourceModes = await captureService.requestedSourceModes
        XCTAssertEqual(requestedSourceModes, [.microphoneOnly])
        let counts = await sttClient.callCounts
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)
        XCTAssertEqual(counts.system, 0)
    }

    func testStopRecordingMixesDualSourcesInMicrophoneThenSystemOrder() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = RecordingMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_096, sampleValue: 0.2))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_096, sampleValue: 0.3))

        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(
            audioConverter.capturedMixedInputs(),
            [output.microphoneAudioURL, output.systemAudioURL]
        )
        XCTAssertEqual(audioConverter.capturedSourceAlignment(), output.sourceAlignment)
    }

    func testAsymmetricSourceCadenceDoesNotInflateSystemChunkTimeline() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = ChunkRangeRecordingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording()

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        for index in 0..<500 {
            let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 160, sampleValue: 0.25))
            await captureService.yield(
                .systemBuffer(
                    systemBuffer,
                    AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0 + (Double(index) * 0.01)))
                ))
        }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let ranges = await sttClient.rangesBySource
        let microphoneRange = try XCTUnwrap(ranges[.microphone])
        let systemRange = try XCTUnwrap(ranges[.system])
        let microphoneSpanMs = microphoneRange.maxEndMs - microphoneRange.minStartMs
        let systemSpanMs = systemRange.maxEndMs - systemRange.minStartMs

        XCTAssertGreaterThan(microphoneSpanMs, 0)
        XCTAssertGreaterThan(systemSpanMs, 0)
        XCTAssertLessThanOrEqual(abs(microphoneSpanMs - systemSpanMs), 1_000)
    }

    func testStartRecordingUsesProvidedTitleAsDisplayName() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        try await service.startRecording(title: "  Q1 Roadmap Standup  ")
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        // Trim is intentional — calendar event titles often have stray
        // whitespace and the user shouldn't see it surface in their library.
        XCTAssertEqual(output.displayName, "Q1 Roadmap Standup")
    }

    func testStartRecordingFallsBackToDateBasedDisplayNameWhenTitleIsBlank() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient
        )

        // Whitespace-only title should not pollute the recording name —
        // we want the same default a manual recording gets.
        try await service.startRecording(title: "   \n  ")
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertTrue(
            output.displayName.hasPrefix("Meeting "),
            "Expected date-based fallback, got \(output.displayName)")
    }

    private func waitForLiveChunkTranscriptionStart(
        _ client: SleepingMeetingSTTClient,
        timeout: Duration = .seconds(1)
    ) async throws {
        let startedAt = ContinuousClock.now
        while await client.liveChunkCallCount == 0 {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for live chunk transcription to start")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForRoutedLiveChunkSelection(
        _ client: LeasingMeetingSTTClient,
        timeout: Duration = .seconds(1)
    ) async throws {
        let startedAt = ContinuousClock.now
        while await client.routedSelections.isEmpty {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for routed live chunk transcription")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func dryRunNextVariantCapabilities(base key: SpeechEngineVariantKey) -> SpeechEngineCapabilities {
        let base = SpeechEngineCapabilityRegistry.capabilities(for: key)
        return SpeechEngineCapabilities(
            key: key,
            supportsNativeLiveDictation: base.supportsNativeLiveDictation,
            supportsTailPreview: base.supportsTailPreview,
            providesWordTimestamps: true,
            supportedLanguages: base.supportedLanguages,
            supportsCustomVocabulary: base.supportsCustomVocabulary,
            modelLifecycle: SpeechEngineModelLifecycle(
                modelName: "Dry Run Next Variant",
                variantID: "dry-run-next-variant",
                selectableVariantIDs: base.modelLifecycle.selectableVariantIDs + ["dry-run-next-variant"],
                approximateDownloadSize: base.modelLifecycle.approximateDownloadSize,
                isUserDeletable: base.modelLifecycle.isUserDeletable,
                minimumMemoryBytes: base.modelLifecycle.minimumMemoryBytes
            ),
            telemetryIdentity: SpeechEngineTelemetryIdentity(
                modelKind: base.telemetryIdentity.modelKind,
                engineVariant: .fixed("dry-run-next-variant")
            )
        )
    }

    private func waitForMeetingSTTCall(
        _ client: CountingMeetingSTTClient,
        timeout: Duration = .seconds(1),
        _ predicate: @escaping ((microphone: Int, system: Int)) -> Bool
    ) async throws {
        let startedAt = ContinuousClock.now
        while !predicate(await client.callCounts) {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for meeting STT call")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForSystemLevel(
        _ service: MeetingRecordingService,
        timeout: Duration = .seconds(1),
        _ predicate: @escaping (Float) -> Bool
    ) async throws {
        let startedAt = ContinuousClock.now
        while !predicate(await service.systemLevel) {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for system level predicate")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForCaptureMode(
        _ service: MeetingRecordingService,
        timeout: Duration = .seconds(1),
        _ predicate: @escaping (CaptureMode) -> Bool
    ) async throws {
        let startedAt = ContinuousClock.now
        while !predicate(await service.captureMode) {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for capture mode predicate")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForCaptureStop(
        _ captureService: MockMeetingAudioCaptureService,
        timeout: Duration = .seconds(1)
    ) async throws {
        let startedAt = ContinuousClock.now
        while await captureService.stopCallCount == 0 {
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for meeting audio capture to stop")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForCaptureHealth(
        _ service: MeetingRecordingService,
        timeout: Duration = .seconds(1),
        _ predicate: @escaping (MeetingCaptureHealthSummary) -> Bool
    ) async throws -> MeetingCaptureHealthSummary {
        let startedAt = ContinuousClock.now
        while true {
            let health = await service.captureHealth
            if predicate(health) {
                return health
            }
            if startedAt.duration(to: .now) > timeout {
                XCTFail("Timed out waiting for capture health predicate; latest health: \(health)")
                return health
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func collectCaptureFailureSignals(
        from stream: AsyncStream<MeetingCaptureFailureSignal>
    ) async -> [MeetingCaptureFailureSignal] {
        var signals: [MeetingCaptureFailureSignal] = []
        for await signal in stream {
            signals.append(signal)
        }
        return signals
    }

    private func value<T>(
        of task: Task<T, Never>,
        timeout: Duration = .seconds(1),
        timeoutMessage: String
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                await task.value
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TestError.timedOut(timeoutMessage)
            }
            guard let value = try await group.next() else {
                throw TestError.timedOut(timeoutMessage)
            }
            group.cancelAll()
            return value
        }
    }

    // MARK: - #605 U3 — cleaned-mic finalize hook

    func testStopRecordingRendersCleanedMicForDualSourceWhenSuppressorLoaded() async throws {
        let captureService = MockMeetingAudioCaptureService()
        // A loaded, non-passthrough suppressor (NLMS over the real streaming
        // wrapper) stands in for the bundled echo model so the render path runs
        // without the proprietary dylib.
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                StreamingMeetingEchoSuppressor(
                    processor: MeetingAecNLMSProcessor(), referenceDelaySamples: 120)
            }
        )

        try await service.startRecording()
        for offset in 0..<1 {
            let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0 + Double(offset)))
            await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
            await captureService.yield(.systemBuffer(systemBuffer, time))
        }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let cleanedURL = try XCTUnwrap(
            output.cleanedMicrophoneAudioURL,
            "a loaded suppressor on a dual-source meeting derives a cleaned mic")
        XCTAssertEqual(cleanedURL.lastPathComponent, "microphone-cleaned.m4a")
        // The cleaned mic is derived; the raw sources stay the source of truth.
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.microphoneAudioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.systemAudioURL.path))
        let decision = try await output.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 10, durationMultiplier: 0, capSeconds: 10)
        )
        XCTAssertEqual(decision.reason, .cleanedUsed)
        XCTAssertEqual(decision.url, cleanedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cleanedURL.path))
    }

    func testStopRecordingReturnsBeforeSlowCleanedMicRendererCompletes() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let renderRelease = MeetingTestAsyncSignal()
        defer { renderRelease.signal() }
        let outputCapture = StopOutputCapture()
        let schedulerProbe = MeetingCleanedMicSchedulerProbe()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                ZeroingMicConditioner()
            },
            cleanedMicrophoneReadinessScheduler: { outputURL, microphoneURL, _, _, _, _, fileManager, _ in
                schedulerProbe.recordCall()
                let fileManagerBox = UncheckedSendableBox(fileManager)
                let task = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                    await renderRelease.wait()
                    if let microphoneURL {
                        try? fileManagerBox.value.removeItem(at: outputURL)
                        try? fileManagerBox.value.copyItem(at: microphoneURL, to: outputURL)
                    }
                    return .rendered(outputURL)
                }
                return .scheduled(outputURL: outputURL, task: task)
            }
        )

        try await service.startRecording()
        for offset in 0..<1 {
            let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0 + Double(offset)))
            await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
            await captureService.yield(.systemBuffer(systemBuffer, time))
        }

        Task {
            do {
                let output = try await service.stopRecording()
                await outputCapture.set(.output(output))
            } catch {
                await outputCapture.set(.failure("\(error)"))
            }
        }

        guard let result = await outputCapture.resultWithin(seconds: 1) else {
            XCTFail("stopRecording() waited for the cleaned-mic renderer to finish")
            return
        }
        let output: MeetingRecordingOutput
        switch result {
        case .output(let stoppedOutput):
            output = stoppedOutput
        case .failure(let message):
            XCTFail("stopRecording() failed: \(message)")
            return
        }
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(schedulerProbe.callCount, 0)
        let cleanedURL = try XCTUnwrap(output.cleanedMicrophoneAudioURL)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cleanedURL.path),
            "Stop returned while the deliberately blocked renderer had not produced an artifact yet"
        )

        renderRelease.signal()
        let decision = try await output.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 2, durationMultiplier: 0, capSeconds: 2)
        )
        XCTAssertEqual(schedulerProbe.callCount, 1)
        XCTAssertEqual(decision.reason, .cleanedUsed)
        XCTAssertEqual(decision.url, cleanedURL)
    }

    func testStopRecordingSkipsCleanedMicForSingleSource() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let conditionerProbe = MeetingMicConditionerFactoryProbe()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                StreamingMeetingEchoSuppressor(
                    processor: MeetingAecNLMSProcessor(), referenceDelaySamples: 120)
            },
            cleanedMicConditionerFactory: {
                conditionerProbe.make()
            }
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNil(
            output.cleanedMicrophoneAudioURL,
            "a mic-only meeting has no system reference to cancel against")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: output.folderURL.appendingPathComponent("microphone-cleaned.m4a").path))
        XCTAssertEqual(
            conditionerProbe.buildCount,
            0,
            "single-source meetings must not schedule or build the cleaned-mic renderer")
        let decision = try await output.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 0.05, durationMultiplier: 0, capSeconds: 0.05)
        )
        XCTAssertEqual(decision.reason, .rawMissingSystemReference)
        XCTAssertEqual(decision.url, output.microphoneAudioURL)
    }

    func testStopRecordingSkipsCleanedMicWhenSuppressorIsPassthrough() async throws {
        // Default factory (no AEC env config) resolves to passthrough → nothing
        // to derive, so a dual-source meeting still yields no cleaned mic.
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient()
        )

        try await service.startRecording()
        for offset in 0..<1 {
            let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0 + Double(offset)))
            await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
            await captureService.yield(.systemBuffer(systemBuffer, time))
        }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let cleanedURL = try XCTUnwrap(
            output.cleanedMicrophoneAudioURL,
            "dual-source meetings schedule the render; missing AEC assets are reported by the readiness result")
        XCTAssertEqual(cleanedURL.lastPathComponent, "microphone-cleaned.m4a")
        let decision = try await output.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 2, durationMultiplier: 0, capSeconds: 2)
        )
        XCTAssertEqual(decision.reason, .rawNoAECAssets)
        XCTAssertEqual(decision.url, output.microphoneAudioURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanedURL.path))
    }

    func testStopRecordingUsesMediaDurationForCleanedMicTimeoutGuard() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let wallClock = MeetingTestWallClock(
            now: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let schedulerProbe = MeetingCleanedMicSchedulerProbe()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: {
                ZeroingMicConditioner()
            },
            wallClockNow: {
                wallClock.now
            },
            cleanedMicrophoneReadinessScheduler: { _, _, _, _, _, _, _, _ in
                schedulerProbe.recordCall()
                return .notScheduled(reason: .rawRenderFailed)
            }
        )

        try await service.startRecording()
        let threshold =
            MeetingCleanedMicrophoneReadinessPolicy.production.capSeconds
            * MeetingCleanedMicrophoneReadinessPolicy.bestMeasuredRealtimeFactor
        wallClock.advance(by: threshold + 1)
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
        await captureService.yield(.microphoneBuffer(microphoneBuffer, time))
        await captureService.yield(.systemBuffer(systemBuffer, time))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertLessThan(output.durationSeconds, 1)
        XCTAssertEqual(
            Double(try XCTUnwrap(output.captureReport).elapsedDurationMs) / 1_000,
            threshold + 1,
            accuracy: 0.001
        )
        XCTAssertNotNil(output.cleanedMicrophoneAudioURL)
        XCTAssertEqual(schedulerProbe.callCount, 0)
        let decision = try await output.resolvedMicrophoneTranscriptionSource()
        XCTAssertEqual(
            schedulerProbe.callCount, 1,
            "above-threshold wall-clock duration must not skip a short captured media render"
        )
        XCTAssertEqual(decision.reason, .rawRenderFailed)
        XCTAssertEqual(decision.url, output.microphoneAudioURL)
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)
        XCTAssertEqual(metadata.echoSuppression?.reasonCode, .rawRenderFailed)
    }

    func testRecoveredSourceGapPreservesTimelineWithoutInflatingCapturedFrames() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )

        try await service.startRecording()
        let buffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25)
        )
        for second in [100.0, 103.0] {
            await captureService.yield(
                .microphoneBuffer(
                    buffer,
                    AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: second))
                ))
        }
        for second in [100.0, 101.0, 102.0, 103.0] {
            await captureService.yield(
                .systemBuffer(
                    buffer,
                    AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: second))
                ))
        }
        wallClock.advance(by: 4)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let microphone = try XCTUnwrap(output.sourceAlignment.microphone)
        let system = try XCTUnwrap(output.sourceAlignment.system)
        XCTAssertEqual(Double(microphone.writtenFrameCount), 96_000, accuracy: 100)
        XCTAssertEqual(microphone.timelineFrameCount, 192_000)
        XCTAssertEqual(Double(system.writtenFrameCount), 192_000, accuracy: 100)
        XCTAssertEqual(system.timelineFrameCount, 192_000)
        let report = try XCTUnwrap(output.captureReport)
        XCTAssertEqual(report.capturedDurationMs, 4_000)
        XCTAssertEqual(
            Double(try XCTUnwrap(report.source(for: .microphone)?.writtenDurationMs)),
            2_000,
            accuracy: 2
        )
        XCTAssertEqual(
            try XCTUnwrap(report.source(for: .microphone)?.coverageRatio),
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            Double(try XCTUnwrap(report.source(for: .system)?.writtenDurationMs)),
            4_000,
            accuracy: 2
        )
    }

    func testPauseDoesNotBecomeTimelinePaddingOrDelayedSourceStart() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let hostClock = MeetingTestAudioHostClock(seconds: 100)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now },
            audioHostTimeNow: { hostClock.now }
        )

        try await service.startRecording()
        let buffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        try await Task.sleep(for: .milliseconds(50))
        hostClock.advance(by: 1)
        wallClock.advance(by: 1)
        await service.pauseRecording()
        hostClock.advance(by: 10)
        wallClock.advance(by: 10)
        await service.resumeRecording()

        await captureService.yield(
            .systemBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        hostClock.advance(by: 1)
        wallClock.advance(by: 1)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let microphone = try XCTUnwrap(output.sourceAlignment.microphone)
        let system = try XCTUnwrap(output.sourceAlignment.system)
        XCTAssertLessThanOrEqual(
            abs(try XCTUnwrap(microphone.timelineFrameCount) - microphone.writtenFrameCount),
            100,
            "the 10-second user pause must not be materialized as recovery padding"
        )
        XCTAssertEqual(system.startOffsetMs, 1_000)
        XCTAssertEqual(output.captureReport?.capturedDurationMs, 2_000)
        XCTAssertEqual(output.captureReport?.elapsedDurationMs, 2_000)
    }

    func testLongPauseHistoryClassifiesLateBuffersWithoutInflatingTimelineOrSourceOffset() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let hostClock = MeetingTestAudioHostClock(seconds: 100)
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now },
            audioHostTimeNow: { hostClock.now }
        )

        try await service.startRecording()
        let buffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 16_000, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        try await Task.sleep(for: .milliseconds(50))

        hostClock.advance(by: 1)
        wallClock.advance(by: 1)
        for _ in 0..<513 {
            await service.pauseRecording()
            hostClock.advance(by: 1)
            wallClock.advance(by: 1)
            await service.resumeRecording()
        }

        // A very late buffer from inside the first pause must remain
        // classifiable even after hundreds of later pause cycles.
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101.5))
            ))

        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        await captureService.yield(
            .systemBuffer(
                buffer,
                AVAudioTime(hostTime: hostClock.now)
            ))
        hostClock.advance(by: 1)
        wallClock.advance(by: 1)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let microphone = try XCTUnwrap(output.sourceAlignment.microphone)
        let system = try XCTUnwrap(output.sourceAlignment.system)
        XCTAssertEqual(Double(microphone.writtenFrameCount), 96_000, accuracy: 100)
        XCTAssertLessThanOrEqual(
            abs(try XCTUnwrap(microphone.timelineFrameCount) - microphone.writtenFrameCount),
            100,
            "evicting old pause ranges must not turn paused time into recovery padding"
        )
        XCTAssertEqual(system.startOffsetMs, 1_000)
        XCTAssertEqual(output.captureReport?.capturedDurationMs, 2_000)
        XCTAssertEqual(output.durationSeconds, 2, accuracy: 0.1)
    }

    func testUntimedLeadingAudioUsesWriterTimelineOriginForSourceAlignment() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let wallClock = MeetingTestWallClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            micConditionerFactory: { PassthroughMicConditioner() },
            wallClockNow: { wallClock.now }
        )

        try await service.startRecording()
        let buffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 48_000, sampleValue: 0.25, sampleRate: 48_000)
        )
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(sampleTime: 0, atRate: 48_000)
            ))
        await captureService.yield(
            .systemBuffer(
                buffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100))
            ))
        await captureService.yield(
            .microphoneBuffer(
                buffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 101))
            ))
        wallClock.advance(by: 2)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let microphone = try XCTUnwrap(output.sourceAlignment.microphone)
        XCTAssertEqual(microphone.startOffsetMs, 0)
        XCTAssertEqual(output.captureReport?.capturedDurationMs, 2_000)
        XCTAssertEqual(output.durationSeconds, 2, accuracy: 0.1)
    }

    private func makeMonoFloatBuffer(
        frameCount: Int,
        sampleValue: Float,
        sampleRate: Double = 16_000
    ) -> AVAudioPCMBuffer? {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ),
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            )
        else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        guard let channelData = buffer.floatChannelData else { return nil }
        for index in 0..<frameCount {
            channelData[0][index] = sampleValue
        }
        return buffer
    }

    private func playableAudioDuration(at url: URL) async throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        XCTAssertGreaterThan(file.length, 0, "playback artifact must contain decodable audio frames")
        let assetDuration = try await AVURLAsset(url: url).load(.duration)
        let duration = assetDuration.seconds
        XCTAssertTrue(duration.isFinite)
        XCTAssertGreaterThan(duration, 0)
        return duration
    }

    // MARK: - ADR-020 §8 — updateNotes

    func testUpdateNotesPersistsNotesIntoLockFileWithoutChangingState() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        let writeBeforeUpdate = try XCTUnwrap(lockStore.writes.last)
        XCTAssertEqual(writeBeforeUpdate.file.state, .recording)
        XCTAssertNil(writeBeforeUpdate.file.notes)

        await service.updateNotes("first jot")

        let writeAfterUpdate = try XCTUnwrap(lockStore.writes.last)
        XCTAssertEqual(writeAfterUpdate.file.notes, "first jot")
        // The state must be preserved — that's the load-bearing reason all
        // lock-file writes route through this single actor (ADR-020 §8).
        XCTAssertEqual(writeAfterUpdate.file.state, .recording)

        await service.cancelRecording()
    }

    func testUpdateNotesWithEmptyOrWhitespaceStoresNil() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        await service.updateNotes("typed something")
        XCTAssertEqual(lockStore.writes.last?.file.notes, "typed something")

        await service.updateNotes("   \n  ")
        XCTAssertNil(lockStore.writes.last?.file.notes, "whitespace-only notes must normalize to nil")

        await service.updateNotes("")
        XCTAssertNil(lockStore.writes.last?.file.notes, "empty notes must normalize to nil")

        await service.cancelRecording()
    }

    func testUpdateNotesIsNoOpWhenNotRecording() async throws {
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: MockMeetingAudioCaptureService(),
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        await service.updateNotes("type without recording")

        XCTAssertTrue(lockStore.writes.isEmpty, "no recording → no lock-file writes")
    }

    func testUpdateMeetingTypePersistsIntoCrashRecoveryLock() async throws {
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: MockMeetingAudioCaptureService(),
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )
        let meetingTypeId = UUID()

        try await service.startRecording()
        await service.updateMeetingType(meetingTypeId)

        XCTAssertEqual(lockStore.writes.last?.file.meetingTypeId, meetingTypeId)
        XCTAssertEqual(lockStore.writes.last?.file.state, .recording)
        await service.cancelRecording()
    }

    func testStopRecordingCarriesMeetingTypeIntoOutputMetadataAndFinalLock() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )
        let meetingTypeId = UUID()

        try await service.startRecording()
        await service.updateMeetingType(meetingTypeId)
        let microphoneBuffer = try XCTUnwrap(
            makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            )
        )

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let metadata = try MeetingRecordingMetadataStore.load(from: output.folderURL)

        XCTAssertEqual(output.meetingTypeId, meetingTypeId)
        XCTAssertEqual(metadata.meetingTypeId, meetingTypeId)
        XCTAssertEqual(lockStore.writes.last?.file.meetingTypeId, meetingTypeId)
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)
    }

    func testStopRecordingCarriesNotesIntoOutput() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let lockStore = RecordingLockFileStore()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: lockStore
        )

        try await service.startRecording()
        await service.updateNotes("notes from the meeting")
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(output.userNotes, "notes from the meeting")
        // Final lock-file write at finalize keeps the notes around so a crash
        // between finalize and Transcription save still recovers them.
        XCTAssertEqual(lockStore.writes.last?.file.notes, "notes from the meeting")
        XCTAssertEqual(lockStore.writes.last?.file.state, .awaitingTranscription)

        // notes.md is written to the meeting folder on finalize so the user
        // can read what they typed in Finder / any editor without launching
        // the app. Snapshot only — not synced with later DB edits.
        let notesURL = MeetingNotesFile.fileURL(for: output.folderURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: notesURL.path))
        let notesContent = try String(contentsOf: notesURL, encoding: .utf8)
        XCTAssertTrue(notesContent.contains("notes from the meeting"))
    }

    func testStopRecordingDoesNotWriteNotesFileWhenNoNotesTaken() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        // No updateNotes call — user attended without typing.
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNil(output.userNotes)
        let notesURL = MeetingNotesFile.fileURL(for: output.folderURL)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: notesURL.path),
            "Empty-notes meeting should not produce a notes.md file"
        )
    }

    // MARK: - Pause / Resume (issue #235)

    func testPauseRecordingSetsCaptureModeToPausedAndZeroesLevels() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        // Push a buffer so levels are non-zero pre-pause.
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1.0))
            ))
        // Yield so the actor processes the buffer before pause.
        try await Task.sleep(for: .milliseconds(20))

        await service.pauseRecording()

        let captureMode = await service.captureMode
        let isPaused = await service.isPaused
        let micLevel = await service.micLevel
        let systemLevel = await service.systemLevel
        XCTAssertEqual(captureMode, .paused)
        XCTAssertTrue(isPaused)
        XCTAssertEqual(micLevel, 0)
        XCTAssertEqual(systemLevel, 0)
    }

    func testResumeRecordingClearsPausedStateAndCaptureModeReturnsToFull() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        await service.pauseRecording()
        await service.resumeRecording()

        let captureMode = await service.captureMode
        let isPaused = await service.isPaused
        XCTAssertEqual(captureMode, .full)
        XCTAssertFalse(isPaused)
    }

    func testMicrophoneMuteWritesSilenceAndKeepsSystemAudioLive() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient,
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let muteState = await service.setMicrophoneMuted(true)
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: true, canMute: true))

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.1))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.1))
            ))
        // The level is set asynchronously when the actor drains a yielded buffer,
        // and it's a stored value with no decay — once non-zero it stays so. Poll
        // (up to 2s) for the system level instead of a fixed sleep: the old 80ms
        // sleep raced the yield→process pipeline under parallel CI load and
        // intermittently read 0. The poll still fails if the level never rises,
        // so it can't mask a real regression.
        var systemLevel = await service.systemLevel
        let levelDeadline = Date().addingTimeInterval(2)
        while systemLevel == 0, Date() < levelDeadline {
            try await Task.sleep(for: .milliseconds(10))
            systemLevel = await service.systemLevel
        }

        let micLevel = await service.micLevel
        XCTAssertEqual(micLevel, 0)
        XCTAssertGreaterThan(systemLevel, 0)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertGreaterThan(output.sourceAlignment.microphone?.writtenFrameCount ?? 0, 0)
        XCTAssertGreaterThan(output.sourceAlignment.system?.writtenFrameCount ?? 0, 0)
        let counts = await sttClient.callCounts
        XCTAssertEqual(counts.microphone, 0)
        XCTAssertGreaterThanOrEqual(counts.system, 1)
    }

    func testStartMicrophoneMutedSilencesFirstBufferAndUnmuteRestoresMic() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let audioConverter = MockMeetingAudioFileConverter()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: audioConverter,
            sttTranscriber: sttClient,
            lockFileStore: RecordingLockFileStore(),
            startMicrophoneMuted: { true }
        )

        try await service.startRecording()
        let muteState = await service.microphoneMuteState
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: true, canMute: true))

        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        let systemBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.1))
            ))
        await captureService.yield(
            .systemBuffer(
                systemBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.1))
            ))

        var systemLevel = await service.systemLevel
        let levelDeadline = Date().addingTimeInterval(2)
        while systemLevel == 0, Date() < levelDeadline {
            try await Task.sleep(for: .milliseconds(10))
            systemLevel = await service.systemLevel
        }

        var micLevel = await service.micLevel
        XCTAssertEqual(micLevel, 0)
        XCTAssertGreaterThan(systemLevel, 0)
        var counts = await sttClient.callCounts
        XCTAssertEqual(counts.microphone, 0)

        let unmuteState = await service.setMicrophoneMuted(false)
        XCTAssertEqual(unmuteState, MeetingMicrophoneMuteState(isMuted: false, canMute: true))

        let unmutedBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                unmutedBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.3))
            ))
        let unmuteDeadline = Date().addingTimeInterval(2)
        counts = await sttClient.callCounts
        while counts.microphone == 0, Date() < unmuteDeadline {
            try await Task.sleep(for: .milliseconds(10))
            counts = await sttClient.callCounts
        }
        micLevel = await service.micLevel
        XCTAssertGreaterThan(micLevel, 0)
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        XCTAssertGreaterThan(output.sourceAlignment.microphone?.writtenFrameCount ?? 0, 0)
    }

    func testStartMicrophoneMutedAppliesToConsecutiveMicrophoneRecordings() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneAndSystem)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore(),
            startMicrophoneMuted: { true }
        )

        try await service.startRecording()
        var muteState = await service.microphoneMuteState
        XCTAssertTrue(muteState.isMuted)
        await service.cancelRecording()

        try await service.startRecording()
        muteState = await service.microphoneMuteState
        XCTAssertTrue(muteState.isMuted)
        await service.cancelRecording()
    }

    func testStartMicrophoneMutedReportsMutedWhileMicrophoneIsStillStarting() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .microphoneAndSystem)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore(),
            startMicrophoneMuted: { true }
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        let canMute = await service.canMuteMicrophone
        let muteState = await service.microphoneMuteState
        XCTAssertFalse(canMute)
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: true, canMute: false))
        let isMuted = await service.isMicrophoneMuted
        XCTAssertTrue(isMuted)
    }

    func testStartMicrophoneMutedIsIgnoredForSystemOnlyRecordings() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore(),
            startMicrophoneMuted: { true }
        )

        try await service.startRecording(sourceMode: .systemOnly)
        defer {
            Task { await service.cancelRecording() }
        }

        let muteState = await service.microphoneMuteState
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: false, canMute: false))
        let isMuted = await service.isMicrophoneMuted
        XCTAssertFalse(isMuted)
    }

    func testMicrophoneMutePreservesQueuedPreMuteAudioByHostTime() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let preMuteHostTime = AVAudioTime.hostTime(
            forSeconds: max(0, ProcessInfo.processInfo.systemUptime - 1)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: preMuteHostTime)
            ))

        await service.setMicrophoneMuted(true)

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(output.sourceAlignment.microphone?.firstHostTime, preMuteHostTime)
        let counts = await sttClient.callCounts
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)
    }

    func testMicrophoneMuteUnmuteAllowsLaterMicAudio() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let sttClient = CountingMeetingSTTClient()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: sttClient,
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        await service.setMicrophoneMuted(true)

        let mutedBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.5))
        await captureService.yield(
            .microphoneBuffer(
                mutedBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.1))
            ))
        try await Task.sleep(for: .milliseconds(20))

        await service.setMicrophoneMuted(false)

        let unmutedBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                unmutedBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: ProcessInfo.processInfo.systemUptime + 0.3))
            ))
        try await Task.sleep(for: .milliseconds(80))

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        let counts = await sttClient.callCounts
        XCTAssertGreaterThanOrEqual(counts.microphone, 1)
    }

    func testMicrophoneMuteIsUnavailableForSystemOnlyRecordings() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording(sourceMode: .systemOnly)
        defer {
            Task { await service.cancelRecording() }
        }

        let canMute = await service.canMuteMicrophone
        XCTAssertFalse(canMute)
        let muteState = await service.setMicrophoneMuted(true)
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: false, canMute: false))
        let isMuted = await service.isMicrophoneMuted
        XCTAssertFalse(isMuted)
    }

    func testStartMicrophoneMutedClearsWhenNilSourceModeResolvesToSystemOnly() async throws {
        let captureService = MockMeetingAudioCaptureService(
            startReport: MeetingAudioCaptureStartReport(sourceMode: .systemOnly)
        )
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore(),
            startMicrophoneMuted: { true }
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        let muteState = await service.microphoneMuteState
        XCTAssertEqual(muteState, MeetingMicrophoneMuteState(isMuted: false, canMute: false))
        let isMuted = await service.isMicrophoneMuted
        XCTAssertFalse(isMuted)
    }

    func testMicrophoneMuteStateClearsAfterCaptureFailure() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let mutedState = await service.setMicrophoneMuted(true)
        XCTAssertEqual(mutedState, MeetingMicrophoneMuteState(isMuted: true, canMute: true))

        await captureService.yield(.error(.captureRuntimeFailure("simulated runtime failure")))
        try await Task.sleep(for: .milliseconds(50))

        let failedState = await service.microphoneMuteState
        XCTAssertEqual(failedState, MeetingMicrophoneMuteState(isMuted: false, canMute: false))
        let setStateAfterFailure = await service.setMicrophoneMuted(false)
        XCTAssertEqual(setStateAfterFailure, MeetingMicrophoneMuteState(isMuted: false, canMute: false))

        await service.cancelRecording()
    }

    func testPauseAndResumeAreNoOpsWhenNotRecording() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        // No active session — both calls must be safe no-ops.
        await service.pauseRecording()
        await service.resumeRecording()

        let isRecording = await service.isRecording
        let isPaused = await service.isPaused
        let captureMode = await service.captureMode
        XCTAssertFalse(isRecording)
        XCTAssertFalse(isPaused)
        XCTAssertEqual(captureMode, .stopped)
    }

    func testRedundantPauseAndResumeAreIdempotent() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        await service.pauseRecording()
        await service.pauseRecording()  // redundant — must not double-account
        let pausedAfterDoublePause = await service.isPaused
        XCTAssertTrue(pausedAfterDoublePause)

        await service.resumeRecording()
        await service.resumeRecording()  // redundant — must not flip back to paused
        let pausedAfterDoubleResume = await service.isPaused
        XCTAssertFalse(pausedAfterDoubleResume)
    }

    func testStopRecordingDurationExcludesPausedTime() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        // Yield so the actor's processingTask drains the buffer to disk
        // before pause flips the discard flag. Without this, the buffer can
        // sit in the events mailbox behind the pause call and stop fails
        // with `noAudioCaptured` on a clean session folder.
        try await Task.sleep(for: .milliseconds(50))

        // Hold the recording in pause for 1s so the accumulated paused
        // duration is comfortably measurable even under heavy CI load.
        // The previous 500ms / 0.3s-slack combo flaked on GitHub macOS
        // runners because the pre-pause buffer yield + actor mailbox
        // drain can spike to ~220ms (only ~50-100ms locally) — that left
        // negative margin against a wallclock of ~510ms minus 300ms slack.
        // Doubling the pause and the slack keeps the proof strength
        // ("at least 600ms of pause was carved out") while leaving 400ms
        // of headroom for scheduler/actor jitter.
        let startedAt = Date()
        await service.pauseRecording()
        try await Task.sleep(for: .milliseconds(1000))
        await service.resumeRecording()

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let stoppedAt = Date()
        let totalWallclock = stoppedAt.timeIntervalSince(startedAt)

        let elapsedDurationSeconds = Double(try XCTUnwrap(output.captureReport).elapsedDurationMs) / 1_000
        XCTAssertLessThan(
            elapsedDurationSeconds,
            totalWallclock,
            "Paused interval must be subtracted from the persisted duration"
        )
        // The pause was 1000ms — assert at least 600ms was carved out
        // (60% of the pause window), still proving subtraction happened
        // while leaving CI-friendly headroom for pre-pause overhead.
        XCTAssertLessThan(
            elapsedDurationSeconds,
            totalWallclock - 0.6
        )
    }

    func testImmediatePauseKeepsAlreadyCapturedAudio() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        let prePauseHostTime = AVAudioTime.hostTime(
            forSeconds: max(0, ProcessInfo.processInfo.systemUptime - 1)
        )
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: prePauseHostTime)
            ))

        await service.pauseRecording()

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertNotNil(output.sourceAlignment.microphone)
        XCTAssertEqual(output.sourceAlignment.microphone?.firstHostTime, prePauseHostTime)
    }

    func testStopRecordingDrainsQueuedTailBuffers() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.25))
        let baseSeconds = max(0, ProcessInfo.processInfo.systemUptime - 1)
        var lastHostTime: UInt64 = 0
        for index in 0..<24 {
            lastHostTime = AVAudioTime.hostTime(forSeconds: baseSeconds + (Double(index) * 0.01))
            await captureService.yield(
                .microphoneBuffer(
                    microphoneBuffer,
                    AVAudioTime(hostTime: lastHostTime)
                ))
        }

        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }

        XCTAssertEqual(output.sourceAlignment.microphone?.lastHostTime, lastHostTime)
    }

    func testStopRecordingWhilePausedSettlesOngoingPauseIntoDuration() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 80_000, sampleValue: 0.25))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 100.0))
            ))
        // Same actor-mailbox ordering caveat as the resume sibling test.
        try await Task.sleep(for: .milliseconds(50))

        let startedAt = Date()
        await service.pauseRecording()
        try await Task.sleep(for: .milliseconds(1000))
        // Stop without resuming — the in-flight pause must still be
        // subtracted from the persisted duration. Pause is held 1s with
        // 0.6s of carved-out slack — same CI-resilience math as the
        // resume-sibling test above (see comment there for the rationale
        // behind doubling from the original 500ms / 0.3s budget).
        let output = try await service.stopRecording()
        defer { try? FileManager.default.removeItem(at: output.folderURL) }
        let stoppedAt = Date()
        let totalWallclock = stoppedAt.timeIntervalSince(startedAt)

        let elapsedDurationSeconds = Double(try XCTUnwrap(output.captureReport).elapsedDurationMs) / 1_000
        XCTAssertLessThan(
            elapsedDurationSeconds,
            totalWallclock - 0.6,
            "Stopping while paused must still subtract the in-flight pause interval"
        )
    }

    func testBuffersDuringPauseAreDiscardedAndDoNotProduceTranscriptUpdates() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        await service.pauseRecording()

        // Push a non-trivial buffer while paused — service must drop it
        // without updating levels and without forwarding to the chunker.
        let microphoneBuffer = try XCTUnwrap(makeMonoFloatBuffer(frameCount: 4_800, sampleValue: 0.6))
        await captureService.yield(
            .microphoneBuffer(
                microphoneBuffer,
                AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 2.0))
            ))
        // Give the actor a chance to process the buffer.
        try await Task.sleep(for: .milliseconds(50))

        let micLevel = await service.micLevel
        XCTAssertEqual(micLevel, 0, "Pause must zero levels and discard incoming mic buffers")
    }

    func testCancelWhilePausedClearsAllPauseStateAndRecordingState() async throws {
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        await service.pauseRecording()
        let pausedBeforeCancel = await service.isPaused
        XCTAssertTrue(pausedBeforeCancel)

        await service.cancelRecording()

        let isPaused = await service.isPaused
        let isRecording = await service.isRecording
        let captureMode = await service.captureMode
        XCTAssertFalse(isPaused, "cancelRecording must clear paused via cleanupState")
        XCTAssertFalse(isRecording)
        XCTAssertEqual(captureMode, .stopped)
    }

    func testRapidPauseResumeStormSettlesInLastUserIntent() async throws {
        // Codex test-coverage agent flagged this as missing. Alternating
        // pause/resume rapidly should not double-count `accumulatedPausedDuration`
        // (resumeRecording's `guard … paused` clause is the safety net),
        // and the final state must match the last call.
        let captureService = MockMeetingAudioCaptureService()
        let service = MeetingRecordingService(
            audioCaptureService: captureService,
            audioConverter: MockMeetingAudioFileConverter(),
            sttTranscriber: CountingMeetingSTTClient(),
            lockFileStore: RecordingLockFileStore()
        )

        try await service.startRecording()
        defer {
            Task { await service.cancelRecording() }
        }

        // Ten alternating toggles, last is `resume` so we expect isPaused=false.
        for _ in 0..<5 {
            await service.pauseRecording()
            await service.resumeRecording()
        }

        let isPaused = await service.isPaused
        let captureMode = await service.captureMode
        XCTAssertFalse(isPaused)
        XCTAssertEqual(captureMode, .full)
    }

    func testLiveTranscriptDoesNotDieAfterPauseResume() async throws {
        // Direct assembler test that defends the captureOrchestrator-reset
        // bug fix (Codex audio P0 + my fresh-eye review). Before the fix,
        // pauseRecording called captureOrchestrator.reset() which zeroed
        // AudioChunker.totalSamplesProcessed; post-resume chunks emitted at
        // startMs near 0; MeetingTranscriptAssembler.apply dedupe filter
        // (`endMs > cutoff`) silently dropped every post-resume word.
        //
        // We simulate the assembler's own flow: pre-pause chunk @ 5s commits
        // `lastCommittedEndMs = 5500`. After pause/resume, the chunker
        // should NOT reset, so the next chunk emits at startMs=10s (not 0).
        // Assembler must accept those words.
        var assembler = MeetingTranscriptAssembler()

        let prePauseChunk = AudioChunker.AudioChunk(samples: [], startMs: 5000, endMs: 10_000)
        let prePauseResult = STTResult(
            text: "before pause",
            words: [
                TimestampedWord(word: "before", startMs: 0, endMs: 200, confidence: 0.9),
                TimestampedWord(word: "pause", startMs: 250, endMs: 500, confidence: 0.9),
            ]
        )
        let prePauseUpdate = assembler.apply(result: prePauseResult, chunk: prePauseChunk, source: .microphone)
        XCTAssertEqual(prePauseUpdate.words.count, 2)

        // After fix: chunker NOT reset on pause, so post-resume chunks
        // continue at higher startMs. Simulate post-resume chunk @ 10s.
        let postResumeChunk = AudioChunker.AudioChunk(samples: [], startMs: 10_000, endMs: 15_000)
        let postResumeResult = STTResult(
            text: "after resume",
            words: [
                TimestampedWord(word: "after", startMs: 0, endMs: 200, confidence: 0.9),
                TimestampedWord(word: "resume", startMs: 250, endMs: 500, confidence: 0.9),
            ]
        )
        let postResumeUpdate = assembler.apply(result: postResumeResult, chunk: postResumeChunk, source: .microphone)
        XCTAssertEqual(
            postResumeUpdate.words.count,
            4,
            "Post-resume words must be retained — regression guard against captureOrchestrator.reset()"
        )
    }
}

private actor BlockingEventsMeetingAudioCaptureService: MeetingAudioCapturing {
    private var continuation: AsyncStream<MeetingAudioCaptureEvent>.Continuation?
    private var stream: AsyncStream<MeetingAudioCaptureEvent>?
    private var eventsWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventsGate: CheckedContinuation<Void, Never>?
    private(set) var eventsCallCount = 0
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    var events: AsyncStream<MeetingAudioCaptureEvent> {
        get async {
            eventsCallCount += 1
            let waiters = eventsWaiters
            eventsWaiters.removeAll()
            waiters.forEach { $0.resume() }

            await withCheckedContinuation { continuation in
                eventsGate = continuation
            }

            if let stream {
                return stream
            }

            let stream = AsyncStream<MeetingAudioCaptureEvent>(bufferingPolicy: .unbounded) {
                self.continuation = $0
            }
            self.stream = stream
            return stream
        }
    }

    func start(sourceMode: MeetingAudioSourceMode?) async throws -> MeetingAudioCaptureStartReport {
        startCallCount += 1
        return MeetingAudioCaptureStartReport(
            microphone: MeetingMicrophoneCaptureStartReport(
                requestedMode: .vpioPreferred,
                effectiveMode: .vpio
            )
        )
    }

    func stop() async {
        stopCallCount += 1
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    func waitForEventsCall() async {
        guard eventsCallCount == 0 else { return }
        await withCheckedContinuation { continuation in
            eventsWaiters.append(continuation)
        }
    }

    func releaseEvents() {
        eventsGate?.resume()
        eventsGate = nil
    }
}

private actor MockMeetingAudioCaptureService: MeetingAudioCapturing {
    private var continuation: AsyncStream<MeetingAudioCaptureEvent>.Continuation?
    private var stream: AsyncStream<MeetingAudioCaptureEvent>?
    private let startReport: MeetingAudioCaptureStartReport
    private var holdStop: Bool
    private var stopGate: CheckedContinuation<Void, Never>?
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var requestedSourceModes: [MeetingAudioSourceMode?] = []

    init(
        startReport: MeetingAudioCaptureStartReport = MeetingAudioCaptureStartReport(
            microphone: MeetingMicrophoneCaptureStartReport(
                requestedMode: .vpioPreferred,
                effectiveMode: .vpio
            )
        ),
        holdStop: Bool = false
    ) {
        self.startReport = startReport
        self.holdStop = holdStop
    }

    var events: AsyncStream<MeetingAudioCaptureEvent> {
        if let stream {
            return stream
        }

        let stream = AsyncStream<MeetingAudioCaptureEvent>(bufferingPolicy: .unbounded) {
            self.continuation = $0
        }
        self.stream = stream
        return stream
    }

    func start(sourceMode: MeetingAudioSourceMode?) async throws -> MeetingAudioCaptureStartReport {
        startCallCount += 1
        requestedSourceModes.append(sourceMode)
        _ = events
        return startReport
    }

    func stop() async {
        stopCallCount += 1
        stopWaiters.forEach { $0.resume() }
        stopWaiters.removeAll()
        if holdStop {
            await withCheckedContinuation { stopGate = $0 }
        }
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    func yield(_ event: MeetingAudioCaptureEvent) {
        continuation?.yield(event)
    }

    func waitForStopCall() async {
        guard stopCallCount == 0 else { return }
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    func releaseStop() {
        holdStop = false
        stopGate?.resume()
        stopGate = nil
    }
}

private actor BlockingStartMeetingAudioCaptureService: MeetingAudioCapturing {
    private let startError: MeetingAudioError?
    private var holdEvents: Bool

    init(startError: MeetingAudioError? = nil, holdEvents: Bool = false) {
        self.startError = startError
        self.holdEvents = holdEvents
    }
    private var continuation: AsyncStream<MeetingAudioCaptureEvent>.Continuation?
    private var stream: AsyncStream<MeetingAudioCaptureEvent>?
    private var startWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var startGate: CheckedContinuation<Void, Never>?
    private var eventsGate: CheckedContinuation<Void, Never>?
    private var eventsWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var eventsCallCount = 0
    private var startReleased = false
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    var events: AsyncStream<MeetingAudioCaptureEvent> {
        get async {
            eventsCallCount += 1
            let waiters = eventsWaiters
            eventsWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            if holdEvents {
                await withCheckedContinuation { continuation in
                    eventsGate = continuation
                }
            }
            if let stream {
                return stream
            }

            let stream = AsyncStream<MeetingAudioCaptureEvent>(bufferingPolicy: .unbounded) {
                self.continuation = $0
            }
            self.stream = stream
            return stream
        }
    }

    func start(sourceMode: MeetingAudioSourceMode?) async throws -> MeetingAudioCaptureStartReport {
        startCallCount += 1
        resumeSatisfiedStartWaiters()

        if !startReleased {
            await withCheckedContinuation { continuation in
                startGate = continuation
            }
        }
        if let startError { throw startError }
        return MeetingAudioCaptureStartReport(
            microphone: MeetingMicrophoneCaptureStartReport(
                requestedMode: .vpioPreferred,
                effectiveMode: .vpio
            )
        )
    }

    func stop() async {
        stopCallCount += 1
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        continuation?.finish()
        continuation = nil
        stream = nil
    }

    func yield(_ event: MeetingAudioCaptureEvent) {
        continuation?.yield(event)
    }

    func waitForEventsCall() async {
        guard eventsCallCount == 0 else { return }
        await withCheckedContinuation { continuation in
            eventsWaiters.append(continuation)
        }
    }

    func releaseEvents() {
        holdEvents = false
        eventsGate?.resume()
        eventsGate = nil
    }

    func waitForStartCall(count: Int = 1) async {
        guard startCallCount < count else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((count, continuation))
        }
    }

    func waitForStopCall() async {
        guard stopCallCount == 0 else { return }
        await withCheckedContinuation { continuation in
            stopWaiters.append(continuation)
        }
    }

    func releaseStart() {
        startReleased = true
        startGate?.resume()
        startGate = nil
    }

    private func resumeSatisfiedStartWaiters() {
        var remaining: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in startWaiters {
            if startCallCount >= waiter.count {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        startWaiters = remaining
    }
}

private enum TestError: Error {
    case lockWriteFailed
    case timedOut(String)
}

private final class RecordingLockFileStore: MeetingRecordingLockFileStoring, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var writes: [(file: MeetingRecordingLockFile, folderURL: URL)] = []
    private(set) var writeAttempts: [(file: MeetingRecordingLockFile, folderURL: URL)] = []
    private(set) var deletes: [URL] = []
    var errorToThrow: Error?

    func write(_ file: MeetingRecordingLockFile, folderURL: URL) throws {
        if let errorToThrow {
            lock.withLock {
                writeAttempts.append((file, folderURL))
            }
            throw errorToThrow
        }
        lock.withLock {
            writeAttempts.append((file, folderURL))
            writes.append((file, folderURL))
        }
    }

    func read(folderURL: URL) throws -> MeetingRecordingLockFile? {
        lock.withLock {
            writes.first { $0.folderURL == folderURL }?.file
        }
    }

    func delete(folderURL: URL) throws {
        lock.withLock {
            deletes.append(folderURL)
        }
    }

    func discoverOrphans(meetingsRoot: URL) throws -> [MeetingRecordingLockFile] {
        []
    }
}

private enum SourceInspectionFailure: CaseIterable, Sendable {
    case attributes, missingSize, audioOpen, missingWithFrames, emptyWithFrames
}

private final class SourceInspectionFileManager: FileManager {
    let failure: SourceInspectionFailure

    init(failure: SourceInspectionFailure) {
        self.failure = failure
        super.init()
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        if URL(fileURLWithPath: path).lastPathComponent == "system-raw.m4a" {
            switch failure {
            case .attributes: throw CocoaError(.fileReadNoPermission)
            case .missingSize: return [:]
            case .missingWithFrames: throw CocoaError(.fileReadNoSuchFile)
            case .audioOpen, .emptyWithFrames: break
            }
        }
        return try super.attributesOfItem(atPath: path)
    }
}

/// Treat even an existence probe as a read of a writer-owned source. Returning
/// false keeps a regressed consumer from opening that path after the deadline.
private final class PendingSourceReadGuard: FileManager {
    private let lock = NSLock()
    private var pendingPath: String?
    private var reads: [String] = []

    var attemptedReads: [String] {
        lock.withLock { reads }
    }

    func forbidReads(at url: URL) {
        lock.withLock { pendingPath = url.path }
    }

    override func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        let forbidden = lock.withLock {
            guard path == pendingPath else { return false }
            reads.append(path)
            return true
        }
        if forbidden { throw CocoaError(.fileReadNoPermission) }
        return try super.attributesOfItem(atPath: path)
    }

    override func fileExists(atPath path: String) -> Bool {
        let forbidden = lock.withLock {
            guard path == pendingPath else { return false }
            reads.append(path)
            return true
        }
        return forbidden ? false : super.fileExists(atPath: path)
    }
}

private final class MockMeetingAudioFileConverter: AudioFileConverting, @unchecked Sendable {
    private let copyFirstInputAsMix: Bool

    init(copyFirstInputAsMix: Bool = false) {
        self.copyFirstInputAsMix = copyFirstInputAsMix
    }

    func convert(fileURL: URL) async throws -> URL {
        fileURL
    }

    func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws {
        if copyFirstInputAsMix, let firstInput = inputURLs.first {
            try FileManager.default.copyItem(at: firstInput, to: outputURL)
            return
        }
        FileManager.default.createFile(atPath: outputURL.path, contents: Data("mixed".utf8))
    }
}

private final class ThrowingMeetingAudioFileConverter: AudioFileConverting, @unchecked Sendable {
    func convert(fileURL: URL) async throws -> URL {
        fileURL
    }

    func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws {
        throw MeetingAudioError.mixFailed("simulated")
    }
}

private final class RecordingMeetingAudioFileConverter: AudioFileConverting, @unchecked Sendable {
    private let lock = NSLock()
    private var mixedInputs: [URL] = []
    private var mixedSourceAlignment: MeetingSourceAlignment?

    func convert(fileURL: URL) async throws -> URL {
        fileURL
    }

    func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws {
        lock.withLock {
            mixedInputs = inputURLs
            mixedSourceAlignment = sourceAlignment
        }
        FileManager.default.createFile(atPath: outputURL.path, contents: Data("mixed".utf8))
    }

    func capturedMixedInputs() -> [URL] {
        lock.withLock { mixedInputs }
    }

    func capturedSourceAlignment() -> MeetingSourceAlignment? {
        lock.withLock { mixedSourceAlignment }
    }
}

private actor SequencedMeetingSTTClient: STTClientProtocol {
    private var remainingResults: [STTResult]

    init(results: [STTResult]) {
        self.remainingResults = results
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        guard !remainingResults.isEmpty else {
            XCTFail("Unexpected extra meeting STT request")
            return STTResult(text: "", words: [])
        }
        return remainingResults.removeFirst()
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private actor SleepingMeetingSTTClient: STTClientProtocol {
    private let liveChunkDelay: Duration
    private(set) var liveChunkCallCount = 0

    init(liveChunkDelay: Duration) {
        self.liveChunkDelay = liveChunkDelay
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        if job == .meetingLiveChunk {
            liveChunkCallCount += 1
            try await Task.sleep(for: liveChunkDelay)
        }
        return STTResult(text: "", words: [])
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private actor PrefixScriptedMeetingSTTClient: STTClientProtocol {
    enum Step: Sendable {
        case result(STTResult, delay: Duration = .zero)
        case dropBackpressure
    }

    private var microphoneSteps: [Step]
    private var systemSteps: [Step]

    init(
        microphoneSteps: [Step] = [],
        systemSteps: [Step] = []
    ) {
        self.microphoneSteps = microphoneSteps
        self.systemSteps = systemSteps
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        let fileName = URL(fileURLWithPath: audioPath).lastPathComponent
        let step: Step
        if fileName.hasPrefix("microphone-"), !microphoneSteps.isEmpty {
            step = microphoneSteps.removeFirst()
        } else if fileName.hasPrefix("system-"), !systemSteps.isEmpty {
            step = systemSteps.removeFirst()
        } else {
            step = .result(STTResult(text: "", words: []))
        }

        switch step {
        case .result(let result, let delay):
            if delay > .zero {
                try await Task.sleep(for: delay)
            }
            return result
        case .dropBackpressure:
            throw STTSchedulerError.droppedDueToBackpressure(job: .meetingLiveChunk)
        }
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private actor PathScriptedMeetingSTTClient: STTClientProtocol {
    enum Response {
        case result(STTResult, delay: Duration = .zero)
        case failure(message: String, delay: Duration = .zero)
    }

    private let responses: [String: Response]

    init(responses: [String: Response]) {
        self.responses = responses
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        guard let response = responses.first(where: { audioPath.contains($0.key) })?.value else {
            return STTResult(text: "", words: [])
        }

        switch response {
        case .result(let result, let delay):
            await waitIgnoringCancellation(for: delay)
            return result
        case .failure(let message, let delay):
            await waitIgnoringCancellation(for: delay)
            throw STTError.transcriptionFailed(message)
        }
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}

    private func waitIgnoringCancellation(for delay: Duration) async {
        guard delay > .zero else { return }
        let startedAt = ContinuousClock.now
        while startedAt.duration(to: .now) < delay {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor CountingMeetingSTTClient: STTClientProtocol {
    private(set) var callCounts: (microphone: Int, system: Int) = (0, 0)

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        let fileName = URL(fileURLWithPath: audioPath).lastPathComponent
        if fileName.hasPrefix("microphone-") {
            callCounts.microphone += 1
        } else if fileName.hasPrefix("system-") {
            callCounts.system += 1
        }
        return STTResult(text: "", words: [])
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private final class ZeroingMicConditioner: MicConditioning, @unchecked Sendable {
    private(set) var diagnostics = MeetingEchoSuppressionDiagnostics(
        processorName: "zeroing-test",
        loaded: true,
        micFrames: 0,
        processedFrames: 0,
        rawFallbackFrames: 0,
        fullReferenceFrames: 0,
        partialReferenceFrames: 0,
        missingReferenceFrames: 0,
        processingFailures: 0,
        currentDelaySamples: 12,
        delayConfidence: 0.75,
        delayEstimateCount: 2,
        rejectedDelayEstimates: 1
    )

    func condition(microphone: [Float], speaker: [Float], hasSpeakerReference: Bool) -> [Float] {
        diagnostics.micFrames += 1
        diagnostics.processedFrames += 1
        if hasSpeakerReference {
            diagnostics.fullReferenceFrames += 1
        } else {
            diagnostics.missingReferenceFrames += 1
        }
        return [Float](repeating: 0, count: microphone.count)
    }

    func reset() {
        diagnostics = MeetingEchoSuppressionDiagnostics(
            processorName: "zeroing-test",
            loaded: true,
            micFrames: 0,
            processedFrames: 0,
            rawFallbackFrames: 0,
            fullReferenceFrames: 0,
            partialReferenceFrames: 0,
            missingReferenceFrames: 0,
            processingFailures: 0,
            currentDelaySamples: 12,
            delayConfidence: 0.75,
            delayEstimateCount: 2,
            rejectedDelayEstimates: 1
        )
    }
}

private final class PreviewIngestHold: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = true
    private var entered = 0
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    var enteredCount: Int {
        lock.withLock { entered }
    }

    func waitUntilEntered() async {
        if lock.withLock({ entered > 0 }) { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if entered > 0 { return true }
                entryWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func enterAndWait() async {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            entered += 1
            let pending = entryWaiters
            entryWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }

        if lock.withLock({ !holding }) { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if !holding { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }

    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            let pending = releaseWaiters
            releaseWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private final class MeetingMicConditionerFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var buildCount: Int {
        lock.withLock { count }
    }

    func make() -> any MicConditioning {
        lock.withLock {
            count += 1
        }
        return ZeroingMicConditioner()
    }
}

private final class MeetingCleanedMicSchedulerProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var callCount: Int {
        lock.withLock { count }
    }

    func recordCall() {
        lock.withLock {
            count += 1
        }
    }
}

private final class MeetingTestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(now: Date) {
        current = now
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}

private final class MeetingTestAudioHostClock: @unchecked Sendable {
    private let lock = NSLock()
    private var hostTime: UInt64

    init(seconds: TimeInterval) {
        hostTime = AVAudioTime.hostTime(forSeconds: seconds)
    }

    var now: UInt64 {
        lock.withLock { hostTime }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            let currentSeconds = AVAudioTime.seconds(forHostTime: hostTime)
            hostTime = AVAudioTime.hostTime(forSeconds: currentSeconds + seconds)
        }
    }
}

private final class MeetingSpeechSelectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var selection: SpeechEngineSelection

    init(_ selection: SpeechEngineSelection) {
        self.selection = selection
    }

    var value: SpeechEngineSelection {
        get { lock.withLock { selection } }
        set { lock.withLock { selection = newValue } }
    }
}

private final class MeetingLiveTranscriptionPreferenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool

    init(_ enabled: Bool) {
        self.enabled = enabled
    }

    var value: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }
}

private final class MeetingTestAsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var didSignal = false

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let immediateContinuation: CheckedContinuation<Void, Never>? = lock.withLock {
                if didSignal {
                    return continuation
                }
                self.continuation = continuation
                return nil
            }
            immediateContinuation?.resume()
        }
    }

    func signal() {
        let continuation = lock.withLock {
            didSignal = true
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private enum StopRecordingTestResult: Sendable {
    case output(MeetingRecordingOutput)
    case failure(String)
}

private actor StopOutputCapture {
    private var result: StopRecordingTestResult?

    func set(_ result: StopRecordingTestResult) {
        self.result = result
    }

    func resultWithin(seconds: TimeInterval) async -> StopRecordingTestResult? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let result {
                return result
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return result
    }
}

private actor LeasingMeetingSTTClient: STTClientProtocol, SpeechEngineRoutedTranscribing,
    SpeechEngineSessionManaging
{
    private let selection: SpeechEngineSelection
    private let capabilities: SpeechEngineCapabilities?
    private var activeLeases: Set<UUID> = []
    private(set) var routedSelections: [SpeechEngineSelection] = []

    init(
        selection: SpeechEngineSelection,
        capabilities: SpeechEngineCapabilities? = nil
    ) {
        self.selection = selection
        self.capabilities = capabilities ?? SpeechEngineCapabilityRegistry.capabilities(for: selection.engine)
    }

    var activeLeaseCount: Int {
        activeLeases.count
    }

    func beginSpeechEngineSession() async -> SpeechEngineLease {
        let lease = SpeechEngineLease(selection: selection, capabilities: capabilities)
        activeLeases.insert(lease.id)
        return lease
    }

    func endSpeechEngineSession(_ lease: SpeechEngineLease) async {
        activeLeases.remove(lease.id)
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        STTResult(text: "", words: [])
    }

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        speechEngine: SpeechEngineSelection,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        if job == .meetingLiveChunk {
            routedSelections.append(speechEngine)
        }
        return STTResult(text: "", words: [])
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private actor ChunkRangeRecordingMeetingSTTClient: STTClientProtocol {
    struct ChunkRange: Sendable {
        var minStartMs: Int
        var maxEndMs: Int
    }

    private(set) var rangesBySource: [AudioSource: ChunkRange] = [:]

    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        let fileName = URL(fileURLWithPath: audioPath).lastPathComponent
        let stem = fileName.replacingOccurrences(of: ".wav", with: "")
        let parts = stem.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
            let startMs = Int(parts[1]),
            let endMs = Int(parts[2])
        else {
            return STTResult(text: "", words: [])
        }

        let source: AudioSource?
        if parts[0] == "microphone" {
            source = .microphone
        } else if parts[0] == "system" {
            source = .system
        } else {
            source = nil
        }

        if let source {
            if let existing = rangesBySource[source] {
                rangesBySource[source] = ChunkRange(
                    minStartMs: min(existing.minStartMs, startMs),
                    maxEndMs: max(existing.maxEndMs, endMs)
                )
            } else {
                rangesBySource[source] = ChunkRange(minStartMs: startMs, maxEndMs: endMs)
            }
        }

        return STTResult(text: "", words: [])
    }

    func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {}

    func backgroundWarmUp() async {}

    func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(.ready)
            continuation.finish()
        }
        return (UUID(), stream)
    }

    func removeWarmUpObserver(id: UUID) async {}

    func isReady() async -> Bool { true }

    func clearModelCache() async {}

    func shutdown() async {}
}

private final class GatedPlaybackConverter: AudioFileConverting, Sendable {
    enum Outcome: Sendable, Equatable { case success, fallback, cancelled }
    let entered = MeetingTestAsyncSignal()
    let release = MeetingTestAsyncSignal()
    let outcome: Outcome

    init(outcome: Outcome) { self.outcome = outcome }
    func convert(fileURL: URL) async throws -> URL { fileURL }
    func mixToM4A(inputURLs: [URL], outputURL: URL, sourceAlignment: MeetingSourceAlignment?) async throws {
        entered.signal()
        await release.wait()
        try Task.checkCancellation()
        if outcome == .fallback { throw MeetingAudioError.mixFailed("Injected mix failure") }
        try FileManager.default.copyItem(at: inputURLs[0], to: outputURL)
    }
}

private final class RejectPlaybackMetadataFileManager: FileManager, @unchecked Sendable {
    override func createFile(atPath path: String, contents data: Data?, attributes attr: [FileAttributeKey: Any]? = nil)
        -> Bool
    {
        if URL(fileURLWithPath: path).lastPathComponent == MeetingRecordingMetadata.fileName { return false }
        return super.createFile(atPath: path, contents: data, attributes: attr)
    }
}
