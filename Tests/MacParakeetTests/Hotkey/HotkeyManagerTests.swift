import XCTest
import IOKit.hidsystem
@testable import MacParakeet
@testable import MacParakeetCore

final class HotkeyManagerTests: XCTestCase {
    private let leftOptionMask = UInt64(NX_DEVICELALTKEYMASK)
    private let rightOptionMask = UInt64(NX_DEVICERALTKEYMASK)
    private let leftShiftMask = UInt64(NX_DEVICELSHIFTKEYMASK)
    private let rightShiftMask = UInt64(NX_DEVICERSHIFTKEYMASK)
    private let leftCommandMask = UInt64(NX_DEVICELCMDKEYMASK)
    private let rightCommandMask = UInt64(NX_DEVICERCMDKEYMASK)

    private func sideSpecificFlags(_ masks: UInt64...) -> CGEventFlags {
        CGEventFlags(rawValue: masks.reduce(0, |))
    }

    /// Builds a manager that sees no pre-held keys or modifiers. Built-in Fn
    /// is admitted only when no other key is held, and the production
    /// providers read the live session keyboard, so a key or modifier the OS
    /// reports as held on the test machine would otherwise change results.
    /// Tests that model held keys install their own provider afterward.
    private func makeManager(
        trigger: HotkeyTrigger,
        gestureMode: HotkeyGestureController.Mode = .doubleTapAndHold
    ) -> HotkeyManager {
        let manager = HotkeyManager(trigger: trigger, gestureMode: gestureMode)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }
        manager.setPhysicalFlagsProviderForTesting { [] }
        return manager
    }

    /// #1142: dictation taps, including filtering non-Fn triggers, must not
    /// share the UI run loop.
    func testTapRunsOnEventTapThreadNotMainRunLoop() throws {
        for trigger in [HotkeyTrigger.fn, .chord(modifiers: ["control", "shift"], keyCode: 15)] {
            let manager = makeManager(trigger: trigger)
            guard manager.start() else {
                throw XCTSkip("Event tap creation needs Input Monitoring permission")
            }
            let source = try XCTUnwrap(manager.runLoopSourceForTesting)
            XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes))
            XCTAssertTrue(CFRunLoopContainsSource(EventTapThread.shared.runLoop, source, .commonModes))
            manager.stop()
            XCTAssertNil(manager.runLoopSourceForTesting)
        }
    }

    func testStartStopCyclesDoNotAccumulateEventTaps() throws {
        let manager = makeManager(trigger: .chord(modifiers: ["control", "shift"], keyCode: 15))
        guard manager.start() else {
            throw XCTSkip("Event tap creation needs Input Monitoring permission")
        }
        manager.stop()
        let baseline = try XCTUnwrap(eventTapCountForThisProcess())
        for _ in 0..<10 {
            XCTAssertTrue(manager.start())
            XCTAssertTrue(manager.start())
            manager.stop()
        }
        XCTAssertEqual(eventTapCountForThisProcess(), baseline)
    }

    func testBareFnUsesListenOnlyTapWithoutChangingOtherHotkeyTapBehavior() {
        let keyUpMask: CGEventMask = 1 << CGEventType.keyUp.rawValue

        XCTAssertEqual(HotkeyManager.eventTapOptions(for: .fn), .listenOnly)
        XCTAssertEqual(HotkeyManager.eventTapOptions(for: .control), .defaultTap)
        XCTAssertEqual(HotkeyManager.eventTapOptions(for: .fnSpace), .defaultTap)
        XCTAssertEqual(
            HotkeyManager.eventTapOptions(for: .fromKeyCode(119)),
            .defaultTap
        )
        XCTAssertEqual(HotkeyManager.eventMask(for: .fn) & keyUpMask, keyUpMask)
        XCTAssertEqual(HotkeyManager.eventMask(for: .control) & keyUpMask, 0)
    }

    func testPassiveFnCleanHoldReleaseStartsAndStopsExactlyOnceDespiteNoise() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_010,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_260,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
    }

    func testPassiveFnOtherKeyCancellationCannotStopOrRestartOnRelease() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 0, timestampMs: 1_200),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
    }

    func testPassiveFnPreHeldModifierBlocksEntireGesture() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
    }

    func testPassiveFnPreHeldOrdinaryKeyRemainingHeldBlocksEntireGesture() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { $0 == 0 }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_300), [])
    }

    func testPassiveFnPreHeldOrdinaryKeyReleasedDuringFnRemainsCancelled() {
        var pressedKeyCodes: Set<UInt16> = [0]
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { pressedKeyCodes.contains($0) }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        pressedKeyCodes.remove(0)
        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_150), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
    }

    func testPassiveFnSingleTapEscapeHeldThroughReleaseCannotStartRecording() {
        let manager = makeManager(trigger: .fn, gestureMode: .singleTapToggle)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 53, timestampMs: 1_050),
            [.escapeWhileIdle]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 53, timestampMs: 1_150), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
    }

    func testEscapeDoesNotCancelWhenSettingIsOff() {
        let manager = makeManager(trigger: .fn, gestureMode: .singleTapToggle)
        manager.shouldCancelOnEscape = { false }
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 53, timestampMs: 1_000),
            [.escapeWhileIdle]
        )

        let keyCodeManager = makeManager(trigger: HotkeyTrigger.fromKeyCode(119), gestureMode: .singleTapToggle)
        keyCodeManager.shouldCancelOnEscape = { false }
        let decision = keyCodeManager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 53,
            timestampMs: 1_000
        )
        XCTAssertEqual(decision.outputs, [.escapeWhileIdle])
        XCTAssertFalse(decision.shouldSwallow)
    }

    func testEscapeDoesNotCancelActiveRecordingWhenSettingIsOff() {
        var cancelOnEscape = false
        let manager = HotkeyManager(
            trigger: HotkeyTrigger.fromKeyCode(119),
            gestureMode: .singleTapToggle
        )
        manager.shouldCancelOnEscape = { cancelOnEscape }

        let start = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_000
        )
        XCTAssertEqual(start.outputs, [.startRecording(mode: .persistent)])

        let ignored = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 53,
            timestampMs: 1_100
        )
        XCTAssertEqual(ignored.outputs, [])
        XCTAssertFalse(ignored.shouldSwallow)

        cancelOnEscape = true
        let cancelled = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 53,
            timestampMs: 1_200
        )
        XCTAssertEqual(cancelled.outputs, [.cancelRecording])
        XCTAssertFalse(cancelled.shouldSwallow)
    }

    func testEscapeClearsPendingHoldWhenCancelSettingIsOff() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.shouldCancelOnEscape = { false }
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 53, timestampMs: 1_020),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
    }

    func testEscapeClearsSecondTapWindowWhenCancelSettingIsOff() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapAndHold)
        manager.shouldCancelOnEscape = { false }
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 53, timestampMs: 1_080),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testPassiveFnTapRecoveryReconcilesPreHeldKeyAndFailsClosed() {
        var pressedKeyCodes: Set<UInt16> = []
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { pressedKeyCodes.contains($0) }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        pressedKeyCodes.insert(0)
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        pressedKeyCodes.remove(0)
        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_100), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])

        // Pressed again: the tap sees the keyDown, so Fn stays blocked. A
        // release the tap saw survives resetToIdle (#1142 follow-up): a stale
        // snapshot key must not block Fn after every take.
        pressedKeyCodes.insert(0)
        _ = manager.modifierKeyDownOutputsForTesting(keyCode: 0, timestampMs: 1_180)
        manager.resetToIdle(flags: [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
    }

    func testPassiveFnContaminatedAdmissionInvalidatesPendingDoubleTapWindow() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_175,
                changedKeyCode: 59
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testPassiveFnModifierTransitionBetweenTapsInvalidatesPendingWindow() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlternate],
                timestampMs: 1_100,
                changedKeyCode: 58
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_125,
                changedKeyCode: 58
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testPassiveFnKeyUpOnlyBetweenTapsInvalidatesPendingWindowOnce() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapAndHold)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertEqual(
            manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_100),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_125), [])
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testPassiveFnKeyUpOnlyDoesNotCancelOwnedPersistentRecording() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [],
            timestampMs: 1_050,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.startRecording(mode: .persistent)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_125,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_150), [])
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.stopRecording]
        )
    }

    func testPassiveFnContaminatedAdmissionPreservesActivePersistentOwnership() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [],
            timestampMs: 1_050,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.startRecording(mode: .persistent)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_125,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_175,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_190,
                changedKeyCode: 59
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.stopRecording]
        )
    }

    func testPassiveFnPreLatchedCapsLockPhysicalKeyStateDoesNotBlockHold() {
        let holdManager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        holdManager.setPhysicalKeyStateProviderForTesting { $0 == 57 }

        XCTAssertEqual(
            holdManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            holdManager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        let tapManager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        tapManager.setPhysicalKeyStateProviderForTesting { $0 == 57 }
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 2_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 2_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 2_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.startRecording(mode: .persistent)]
        )
    }

    func testPassiveFnPreLatchedCapsLockAllowsHoldAndDoubleTap() {
        let holdManager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        holdManager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            holdManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            holdManager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(
            holdManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording]
        )

        let tapManager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        tapManager.setPhysicalKeyStateProviderForTesting { _ in false }
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 2_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 2_050,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 2_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.startRecording(mode: .persistent)]
        )
    }

    func testPassiveFnCapsLockTransitionBetweenTapsAndDuringHoldCancels() {
        let tapManager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)
        tapManager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = tapManager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        _ = tapManager.modifierFlagsChangedOutputsForTesting(
            flags: [],
            timestampMs: 1_050,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_100,
                changedKeyCode: 57
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(
            tapManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )

        let holdManager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        holdManager.setPhysicalKeyStateProviderForTesting { _ in false }
        _ = holdManager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 2_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            holdManager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(
            holdManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 2_100,
                changedKeyCode: 57
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            holdManager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 2_150,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testPassiveFnRecoveryAllowsPreLatchedCapsLockWhenKeyStateReportsDown() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { $0 == 57 }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            []
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
    }

    func testPassiveFnRecoveryAllowsPreLatchedCapsLock() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            []
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording]
        )
    }

    func testPassiveFnRecoveryCancelsPendingGestureWhenCapsLockTurnsOn() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_150,
                changedKeyCode: 57
            ),
            []
        )
    }

    func testPassiveFnRecoveryCancelsPendingGestureWhenCapsLockTurnsOff() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_000,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
    }

    func testPassiveFnRecoveryCapsLockDeltaCancelsActiveHoldExactlyOnce() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                triggerKeyPressed: true,
                timestampMs: 1_100
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                triggerKeyPressed: true,
                timestampMs: 1_150
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
    }

    func testPassiveFnReleaseOfObservedOtherKeyCancelsGesture() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 0, timestampMs: 1_150),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .cancelRecording,
            ])
        XCTAssertEqual(
            manager.modifierKeyUpOutputsForTesting(keyCode: 0, timestampMs: 1_200),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testPassiveFnOtherModifierTransitionCancelsWithoutPostCancelStop() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_200,
                changedKeyCode: 59
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_220,
                changedKeyCode: 59
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testPassiveFnCapsLockTransitionCancelsPendingGesture() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskAlphaShift],
                timestampMs: 1_050,
                changedKeyCode: 57
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlphaShift],
                timestampMs: 1_100,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testPassiveFnTapRecoveryAndResetCannotDuplicateActions() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000,
            changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
        )
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn],
                triggerKeyPressed: true,
                timestampMs: 1_050
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])

        manager.suppressUntilReset()
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_200,
                changedKeyCode: HotkeyTrigger.canonicalFnKeyCode
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
    }

    func testDoubleTapOnlyGestureModeDoesNotStartHoldRecording() {
        let manager = makeManager(trigger: .fn, gestureMode: .doubleTapOnly)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .showReadyForSecondTap,
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100
            ),
            [.startRecording(mode: .persistent)]
        )
    }

    func testRecoverFromDisabledTapPreservesArmedHoldStartWhileTriggerHeld() {
        // Regression: holding Fn to start a new dictation in the ~1s window right
        // after a previous one pastes did nothing. The Instant-Dictation warm-mic
        // restart disables the CGEvent tap; on recovery (no active recording yet)
        // the manager hard-reset the gesture and cancelled the armed start, and
        // since Fn was still held no new edge re-armed it.
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        // Fresh Fn press arms the startup debounce; the start has not fired yet.
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )

        // Tap disabled + recovered while Fn is still physically held.
        manager.recoverFromDisabledTapForTesting(
            flags: [.maskSecondaryFn],
            triggerKeyPressed: true,
            timestampMs: 1_050
        )

        // The pending start must survive the recovery and still fire.
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
    }

    func testRecoverFromDisabledTapStillResetsPendingStartWhenTriggerReleased() {
        // The preserve path is gated on the trigger still being held — if it was
        // released, recovery must still clear the stale pending start (no phantom).
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )

        manager.recoverFromDisabledTapForTesting(
            flags: [],
            triggerKeyPressed: false,
            timestampMs: 1_050
        )

        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
    }

    func testHoldOnlyGestureModeStartsAndStopsHoldRecording() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
    }

    func testSingleTapToggleModifierStartsOnBareReleaseAndStopsOnNextBareRelease() {
        let manager = makeManager(trigger: .fn, gestureMode: .singleTapToggle)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.startRecording(mode: .persistent)]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_250
            ),
            [.stopRecording]
        )
    }

    func testSingleTapToggleModifierIgnoresNonBareShortcutUse() {
        let manager = makeManager(trigger: .command, gestureMode: .singleTapToggle)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 8, timestampMs: 1_025),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            []
        )
    }

    func testHoldOnlyCommandCancelsBeforeStartupWhenUsedAsChord() {
        let manager = makeManager(trigger: .command, gestureMode: .holdOnly)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 8, timestampMs: 1_025),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
    }

    func testSuppressedHoldOnlyManagerDoesNotStartUntilReset() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)

        manager.suppressUntilReset()

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_100
            ),
            []
        )

        manager.resetToIdle(flags: [])

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
    }

    func testDoubleTapOnlyGestureModeWorksForKeyCodeTriggers() {
        let trigger = HotkeyTrigger.fromKeyCode(119)
        let manager = makeManager(trigger: trigger, gestureMode: .doubleTapOnly)

        let firstDown = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_000
        )
        XCTAssertEqual(firstDown.outputs, [])
        XCTAssertTrue(firstDown.shouldSwallow)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        let firstUp = manager.keyCodeEventDecisionForTesting(
            type: .keyUp,
            keyCode: 119,
            timestampMs: 1_050
        )
        XCTAssertEqual(firstUp.outputs, [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap])
        XCTAssertTrue(firstUp.shouldSwallow)

        let secondDown = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_100
        )
        XCTAssertEqual(secondDown.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(secondDown.shouldSwallow)
    }

    func testHoldOnlyGestureModeWorksForKeyCodeTriggers() {
        let trigger = HotkeyTrigger.fromKeyCode(119)
        let manager = makeManager(trigger: trigger, gestureMode: .holdOnly)

        let keyDown = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_000
        )
        XCTAssertEqual(
            keyDown.outputs,
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertTrue(keyDown.shouldSwallow)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])

        let keyUp = manager.keyCodeEventDecisionForTesting(
            type: .keyUp,
            keyCode: 119,
            timestampMs: 1_250
        )
        XCTAssertEqual(
            keyUp.outputs,
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertTrue(keyUp.shouldSwallow)
    }

    func testSingleTapToggleGestureModeWorksForKeyCodeTriggers() {
        let trigger = HotkeyTrigger.fromKeyCode(119)
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        let firstDown = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_000
        )
        XCTAssertEqual(firstDown.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(firstDown.shouldSwallow)

        let firstUp = manager.keyCodeEventDecisionForTesting(
            type: .keyUp,
            keyCode: 119,
            timestampMs: 1_050
        )
        XCTAssertEqual(firstUp.outputs, [])
        XCTAssertTrue(firstUp.shouldSwallow)

        let secondDown = manager.keyCodeEventDecisionForTesting(
            type: .keyDown,
            keyCode: 119,
            timestampMs: 1_200
        )
        XCTAssertEqual(secondDown.outputs, [.stopRecording])
        XCTAssertTrue(secondDown.shouldSwallow)
    }

    func testHoldOnlyGestureModeStopsChordWhenRequiredModifierReleasesFirst() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control", "shift"], keyCode: 15)
        let manager = makeManager(trigger: trigger, gestureMode: .holdOnly)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        XCTAssertEqual(
            keyDown.outputs,
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertTrue(keyDown.shouldSwallow)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])

        let flagsChanged = manager.chordEventDecisionForTesting(
            type: .flagsChanged,
            keyCode: 0,
            flags: 0,
            timestampMs: 1_250
        )
        XCTAssertEqual(
            flagsChanged.outputs,
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertFalse(flagsChanged.shouldSwallow)

        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_300
        )
        XCTAssertEqual(keyUp.outputs, [])
        XCTAssertTrue(keyUp.shouldSwallow)
    }

    func testSingleTapToggleGestureModeWorksForFnSpaceChord() {
        let trigger = HotkeyTrigger.fnSpace
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        let firstDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 49,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        XCTAssertEqual(firstDown.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(firstDown.shouldSwallow)

        let firstUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 49,
            flags: trigger.chordEventFlags,
            timestampMs: 1_050
        )
        XCTAssertEqual(firstUp.outputs, [])
        XCTAssertTrue(firstUp.shouldSwallow)

        let secondDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 49,
            flags: trigger.chordEventFlags,
            timestampMs: 1_200
        )
        XCTAssertEqual(secondDown.outputs, [.stopRecording])
        XCTAssertTrue(secondDown.shouldSwallow)
    }

    func testControlFunctionKeyChordToleratesPhantomFnFlagBit() {
        // A clean ⌃F19 trigger fires whether or not the event carries the
        // phantom NX_SECONDARYFNMASK bit macOS sets on hardware F-key presses.
        // The recorder relies on this to store F-key chords without "fn".
        // Real extra modifiers are a different case and must not match.
        let trigger = HotkeyTrigger.chord(modifiers: ["control"], keyCode: 80)

        for phantomFn in [CGEventFlags.maskSecondaryFn.rawValue, 0] {
            let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

            let keyDown = manager.chordEventDecisionForTesting(
                type: .keyDown,
                keyCode: 80,
                flags: trigger.chordEventFlags | phantomFn,
                timestampMs: 1_000
            )
            XCTAssertEqual(keyDown.outputs, [.startRecording(mode: .persistent)])
            XCTAssertTrue(keyDown.shouldSwallow)
        }
    }

    func testCommandDChordDoesNotFireWhenShiftIsAlsoHeld() {
        // #1237: ⌘D is an exact chord. ⇧⌘D must reach the front app.
        let trigger = HotkeyTrigger.chord(modifiers: ["command"], keyCode: 2)
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        let shifted = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 2,
            flags: trigger.chordEventFlags | CGEventFlags.maskShift.rawValue,
            timestampMs: 1_000
        )
        XCTAssertEqual(shifted.outputs, [])
        XCTAssertFalse(shifted.shouldSwallow)

        let repeatAfterShiftReleased = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 2,
            flags: trigger.chordEventFlags,
            timestampMs: 1_050
        )
        XCTAssertEqual(repeatAfterShiftReleased.outputs, [])
        XCTAssertFalse(repeatAfterShiftReleased.shouldSwallow)

        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 2,
            flags: trigger.chordEventFlags,
            timestampMs: 1_080
        )
        XCTAssertEqual(keyUp.outputs, [])
        XCTAssertFalse(keyUp.shouldSwallow)

        let exact = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 2,
            flags: trigger.chordEventFlags,
            timestampMs: 1_100
        )
        XCTAssertEqual(exact.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(exact.shouldSwallow)
    }

    func testControlFunctionKeyChordDoesNotFireWhenShiftIsAlsoHeld() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control"], keyCode: 80)
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        let shifted = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 80,
            flags: trigger.chordEventFlags
                | CGEventFlags.maskShift.rawValue
                | CGEventFlags.maskSecondaryFn.rawValue,
            timestampMs: 1_000
        )
        XCTAssertEqual(shifted.outputs, [])
        XCTAssertFalse(shifted.shouldSwallow)
    }

    func testHoldChordContinuesWhenShiftIsPressedAfterStart() {
        let trigger = HotkeyTrigger.chord(modifiers: ["command"], keyCode: 2)
        let manager = makeManager(trigger: trigger, gestureMode: .holdOnly)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 2,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        XCTAssertEqual(
            keyDown.outputs,
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])

        let shiftAdded = manager.chordEventDecisionForTesting(
            type: .flagsChanged,
            keyCode: 56,
            flags: trigger.chordEventFlags | CGEventFlags.maskShift.rawValue,
            timestampMs: 1_200
        )
        XCTAssertEqual(shiftAdded.outputs, [])

        let repeated = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 2,
            flags: trigger.chordEventFlags | CGEventFlags.maskShift.rawValue,
            timestampMs: 1_250
        )
        XCTAssertEqual(repeated.outputs, [])
        XCTAssertTrue(repeated.shouldSwallow)

        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 2,
            flags: trigger.chordEventFlags | CGEventFlags.maskShift.rawValue,
            timestampMs: 1_400
        )
        XCTAssertEqual(
            keyUp.outputs,
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertTrue(keyUp.shouldSwallow)
    }

    func testControlBacktickChordStartsHandsFreeDictation() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control"], keyCode: 50)
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 50,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )

        XCTAssertEqual(keyDown.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(keyDown.shouldSwallow)
    }

    func testDefaultFnSpaceChordCancelsPendingPushToTalkBeforeHandsFreeStarts() {
        let pushToTalk = HotkeyManager(
            trigger: .defaultPushToTalk,
            gestureMode: .holdOnly,
            startupDebounceMs: FnKeyStateMachine.defaultTapThresholdMs
        )
        pushToTalk.setPhysicalKeyStateProviderForTesting { _ in false }
        let handsFree = makeManager(trigger: .fnSpace, gestureMode: .singleTapToggle)

        XCTAssertEqual(
            pushToTalk.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultTapThresholdMs)]
        )

        XCTAssertEqual(
            pushToTalk.modifierKeyDownOutputsForTesting(keyCode: 49, timestampMs: 1_200),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
        XCTAssertEqual(pushToTalk.startupDebounceElapsedForTesting(), [])

        let handsFreeStart = handsFree.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 49,
            flags: HotkeyTrigger.fnSpace.chordEventFlags,
            timestampMs: 1_200
        )
        XCTAssertEqual(handsFreeStart.outputs, [.startRecording(mode: .persistent)])
        XCTAssertTrue(handsFreeStart.shouldSwallow)
    }

    func testHoldOnlyGestureModeWorksForModifierChordTriggers() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["control", "option"])
        let manager = makeManager(trigger: trigger, gestureMode: .holdOnly)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskControl, .maskAlternate],
                timestampMs: 1_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_250
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
    }

    func testSingleTapToggleModifierChordStartsOnBareRelease() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["control", "option"])
        let manager = makeManager(trigger: trigger, gestureMode: .singleTapToggle)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskControl, .maskAlternate],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_050
            ),
            [.startRecording(mode: .persistent)]
        )
    }

    func testTapRecoveryResetsPendingModifierGesture() {
        let manager = makeManager(trigger: .fn)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        manager.recoverFromDisabledTapForTesting(flags: [])

        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testTapRecoveryPreservesPendingStartWhileModifierHeld() {
        // Counterpart to testTapRecoveryResetsPendingModifierGesture (which
        // recovers with the trigger released and resets). Here Fn is STILL held
        // through the recovery. Previously the manager reset and cancelled the
        // armed start even while held, so holding Fn right after a paste (when the
        // Instant-Dictation warm-mic restart disables the tap) did nothing until
        // the user released and re-pressed. Now the pending start is preserved and
        // still fires on the debounce.
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )

        // Tap disabled + recovered while Fn is still physically held.
        manager.recoverFromDisabledTapForTesting(flags: [.maskSecondaryFn])

        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
    }

    func testTapRecoveryDuringActiveHoldToTalkStopsOnRelease() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_150
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_500
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
    }

    func testHoldToTalkStopTailDelaysStopCallback() {
        let manager = HotkeyManager(
            trigger: .fn,
            holdToTalkStopTailMs: 20
        )
        manager.setPhysicalKeyStateProviderForTesting { _ in false }
        var stopCount = 0
        let stopExpectation = expectation(description: "stop callback fires after tail")
        manager.onStopRecording = {
            stopCount += 1
            stopExpectation.fulfill()
        }

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [],
                timestampMs: 1_500
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertEqual(stopCount, 0)
        manager.resetToIdle(flags: [])

        wait(for: [stopExpectation], timeout: 1.0)
        XCTAssertEqual(stopCount, 1)
    }

    /// Startup finishing during the stop tail must not resume the ending take:
    /// a re-press then starts a new gesture instead of being ignored.
    func testSyncDuringStopTailLeavesTheEndingTakeAlone() {
        let manager = HotkeyManager(trigger: .fn, gestureMode: .holdOnly, holdToTalkStopTailMs: 50)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_000)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        _ = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_500)

        manager.syncRecordingMode(.holdToTalk)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_550),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
    }

    func testStopTailSignalsPendingThenStops() {
        let manager = HotkeyManager(trigger: .fn, holdToTalkStopTailMs: 20)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }
        var pending = 0
        var cancelled = 0
        let stopped = expectation(description: "stop after tail")
        manager.onStopPending = { pending += 1 }
        manager.onStopPendingCancelled = { cancelled += 1 }
        manager.onStopRecording = {
            XCTAssertEqual(pending, 1, "the UI hears about the release before the stop")
            stopped.fulfill()
        }

        _ = manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_000)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        _ = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_500)
        XCTAssertEqual(pending, 1)

        wait(for: [stopped], timeout: 1.0)
        XCTAssertEqual(cancelled, 0)
    }

    func testAbandonedStopTailSignalsPendingCancelled() {
        let manager = HotkeyManager(trigger: .fn, holdToTalkStopTailMs: 50)
        manager.setPhysicalKeyStateProviderForTesting { _ in false }
        var pending = 0
        var cancelled = 0
        manager.onStopPending = { pending += 1 }
        manager.onStopPendingCancelled = { cancelled += 1 }
        manager.onStopRecording = { XCTFail("an abandoned tail must not stop") }

        _ = manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_000)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        _ = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_500)
        XCTAssertEqual(pending, 1)

        manager.suppressUntilReset()
        XCTAssertEqual(cancelled, 1)
        manager.suppressUntilReset()
        XCTAssertEqual(cancelled, 1, "only a pending tail reports cancellation")

        let settle = expectation(description: "tail window passes")
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) { settle.fulfill() }
        wait(for: [settle], timeout: 1.0)
    }

    /// Some app posted a keyDown without its keyUp, so the session snapshot
    /// reports the key held forever. Once the tap sees that key released,
    /// bare Fn is admitted again.
    func testPassiveFnIgnoresSnapshotKeyTheTapSawReleased() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { $0 == 9 }

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_000),
            [],
            "a snapshot-held key still blocks Fn"
        )
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_100)

        _ = manager.modifierKeyDownOutputsForTesting(keyCode: 9, timestampMs: 1_200)
        _ = manager.modifierKeyUpOutputsForTesting(keyCode: 9, timestampMs: 1_300)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 2_000),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
    }

    func testPassiveFnTrustsSnapshotAgainAfterKeyDownOrTapRecovery() {
        let manager = makeManager(trigger: .fn, gestureMode: .holdOnly)
        manager.setPhysicalKeyStateProviderForTesting { $0 == 9 }

        _ = manager.modifierKeyUpOutputsForTesting(keyCode: 9, timestampMs: 1_000)
        _ = manager.modifierKeyDownOutputsForTesting(keyCode: 9, timestampMs: 1_100)
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_200),
            [],
            "a keyDown after the release means the key really is held"
        )
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_300)

        _ = manager.modifierKeyUpOutputsForTesting(keyCode: 9, timestampMs: 1_400)
        _ = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_500)
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [.maskSecondaryFn], timestampMs: 1_600),
            [],
            "after a disabled tap, events may have been missed, so the snapshot counts again"
        )
    }

    func testTapRecoveryDuringActiveHoldWithAdditionalModifierCancelsOnRelease() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_200
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_300
            ),
            []
        )
    }

    func testTapRecoveryDuringSideSpecificHoldWithOppositeSideCancelsImmediately() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask,
                    rightOptionMask
                ),
                timestampMs: 1_200
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask
                ),
                timestampMs: 1_300
            ),
            []
        )
    }

    func testTapRecoveryDuringActiveHoldToTalkStopsIfReleaseWasMissed() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [],
                timestampMs: 1_500
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_600
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testTapRecoveryDuringPersistentRecordingPreservesStopGesture() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [],
            timestampMs: 1_050
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_100
            ),
            [.startRecording(mode: .persistent)]
        )

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [],
                timestampMs: 1_150
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_200
            ),
            [.stopRecording]
        )
    }

    func testTapRecoveryDuringActiveChordHoldStopsAndSuppressesLaterKeyUp() {
        let trigger = HotkeyTrigger.chord(modifiers: ["command"], keyCode: 49)
        let manager = makeManager(trigger: trigger)

        manager.resumeRecording(mode: .holdToTalk)

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: [],
                triggerKeyPressed: true,
                timestampMs: 1_500
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
        XCTAssertEqual(
            manager.chordTriggerKeyUpOutputsForTesting(timestampMs: 1_550),
            []
        )
    }

    func testSyncedPersistentRecordingFromExternalSurfaceMakesFnPressStop() {
        let manager = makeManager(trigger: .fn)

        manager.syncRecordingMode(.persistent)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [.stopRecording]
        )
    }

    func testSyncedPersistentRecordingSuppressesHoldOnlyPeerUntilReset() {
        let manager = makeManager(trigger: .option, gestureMode: .holdOnly)

        manager.syncRecordingMode(.persistent)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlternate],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])

        manager.resetToIdle(flags: [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlternate],
                timestampMs: 2_000
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
    }

    func testChordTriggerKeyUpPassesThroughWhenChordWasNotHandled() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control", "shift"], keyCode: 15)
        let manager = makeManager(trigger: trigger)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_000
        )
        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_050
        )

        XCTAssertEqual(keyDown.outputs, [])
        XCTAssertFalse(keyDown.shouldSwallow)
        XCTAssertEqual(keyUp.outputs, [])
        XCTAssertFalse(keyUp.shouldSwallow)
    }

    func testChordTriggerKeyUpSwallowsAfterHandledKeyDown() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control", "shift"], keyCode: 15)
        let manager = makeManager(trigger: trigger)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_050
        )

        XCTAssertEqual(
            keyDown.outputs,
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        XCTAssertTrue(keyDown.shouldSwallow)
        XCTAssertEqual(keyUp.outputs, [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap])
        XCTAssertTrue(keyUp.shouldSwallow)
    }

    func testChordTriggerWithoutRequiredModifiersInterruptsPendingSecondTap() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control", "shift"], keyCode: 15)
        let manager = makeManager(trigger: trigger)

        _ = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        _ = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_050
        )

        let bareKeyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_100
        )
        let bareKeyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_150
        )
        let nextChordKeyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_200
        )

        XCTAssertEqual(bareKeyDown.outputs, [.cancelStartupDebounce, .cancelHoldWindow])
        XCTAssertFalse(bareKeyDown.shouldSwallow)
        XCTAssertEqual(bareKeyUp.outputs, [])
        XCTAssertFalse(bareKeyUp.shouldSwallow)
        XCTAssertEqual(
            nextChordKeyDown.outputs,
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        XCTAssertTrue(nextChordKeyDown.shouldSwallow)
    }

    func testChordTriggerKeyUpSwallowsAfterModifierReleasedFirst() {
        let trigger = HotkeyTrigger.chord(modifiers: ["control", "shift"], keyCode: 15)
        let manager = makeManager(trigger: trigger)

        let keyDown = manager.chordEventDecisionForTesting(
            type: .keyDown,
            keyCode: 15,
            flags: trigger.chordEventFlags,
            timestampMs: 1_000
        )
        let flagsChanged = manager.chordEventDecisionForTesting(
            type: .flagsChanged,
            keyCode: 0,
            flags: 0,
            timestampMs: 1_050
        )
        let keyUp = manager.chordEventDecisionForTesting(
            type: .keyUp,
            keyCode: 15,
            flags: 0,
            timestampMs: 1_100
        )

        XCTAssertTrue(keyDown.shouldSwallow)
        XCTAssertEqual(
            flagsChanged.outputs,
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
        XCTAssertFalse(flagsChanged.shouldSwallow)
        XCTAssertEqual(keyUp.outputs, [])
        XCTAssertTrue(keyUp.shouldSwallow)
    }

    func testAdditionalModifierInterruptsBareFnBeforeStartup() {
        let manager = makeManager(trigger: .fn)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn],
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_050,
                changedKeyCode: 59
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_100
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
    }

    func testRegularKeyInterruptsBareFnAndCancelsPendingTimers() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )

        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(
                keyCode: 0,
                timestampMs: 1_050
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
    }

    func testRegularKeyInterruptsConfirmedFnHoldAndCancelsImmediately() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.holdWindowElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(
                keyCode: 0,
                timestampMs: 1_450
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .cancelRecording,
            ]
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_500
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
    }

    func testAdditionalModifierSilentlyDiscardsAfterProvisionalStartup() {
        let manager = makeManager(trigger: .fn)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskSecondaryFn],
            timestampMs: 1_000
        )

        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskSecondaryFn, .maskControl],
                timestampMs: 1_175,
                changedKeyCode: 59
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .discardRecording(showReadyPill: false),
            ]
        )
    }

    // MARK: - Side-Specific Modifier Detection

    func testSideSpecificRightCommandTriggersFromChangedKeyCodeWhenSideFlagsAreMissing() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000,
                changedKeyCode: 54
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testSideSpecificRightCommandIgnoresLeftCommandWhenSideFlagsAreMissing() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000,
                changedKeyCode: 55
            ),
            []
        )
    }

    func testSideSpecificRightCommandReleaseFromChangedKeyCodeWhenSideFlagsAreMissing() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskCommand],
            timestampMs: 1_000,
            changedKeyCode: 54
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: 54
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testPreheldModifierAllowsPushToTalkOnlyAfter100msAndCanBeReleased() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let shift = sideSpecificFlags(CGEventFlags.maskShift.rawValue, leftShiftMask)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for trigger in [HotkeyTrigger.control, left] {
            for mode in [HotkeyGestureController.Mode.holdOnly, .doubleTapAndHold] {
                for gap: UInt64 in [99, 100] {
                    let manager = makeManager(trigger: trigger, gestureMode: mode)
                    func change(
                        _ flags: CGEventFlags, _ code: UInt16, _ time: UInt64
                    ) -> [HotkeyGestureController.Output] {
                        manager.modifierFlagsChangedOutputsForTesting(
                            flags: flags, timestampMs: time, changedKeyCode: code)
                    }
                    _ = change(shift, 56, 1_000)
                    // The remapper reports Control's side only on Shift release.
                    let down = change([shift, .maskControl], 59, 1_000 + gap)
                    XCTAssertEqual(down.contains(.scheduleStartupDebounce(milliseconds: 100)), gap == 100)
                    XCTAssertEqual(change(control, 56, 1_150), [])
                    XCTAssertEqual(
                        manager.startupDebounceElapsedForTesting(),
                        gap == 100 ? [.startRecording(mode: .holdToTalk)] : [])
                    XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
                    XCTAssertEqual(change([], 59, 1_600).contains(.stopRecording), gap == 100)
                }
            }
        }
    }

    func testPreheldModifiersNeverParticipateInTaps() {
        for mode in [HotkeyGestureController.Mode.doubleTapAndHold, .doubleTapOnly, .singleTapToggle] {
            let manager = makeManager(trigger: .control, gestureMode: mode)
            func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
            }
            if mode != .singleTapToggle {
                _ = change(.maskControl, 59, 1_000)
                XCTAssertTrue(change([], 59, 1_050).contains(.showReadyForSecondTap))
            }
            _ = change(.maskShift, 56, 1_080)
            for time: UInt64 in [1_200, 1_350] {
                let down = change([.maskShift, .maskControl], 59, time)
                XCTAssertFalse(down.contains(.startRecording(mode: .persistent)))
                XCTAssertEqual(down.contains(.scheduleStartupDebounce(milliseconds: 100)), mode == .doubleTapAndHold)
                let up = change(.maskShift, 59, time + 40)
                XCTAssertFalse(up.contains(.showReadyForSecondTap))
                XCTAssertFalse(up.contains(.startRecording(mode: .persistent)))
            }
            _ = change([], 56, 1_420)
            XCTAssertFalse(change(.maskControl, 59, 1_500).contains(.startRecording(mode: .persistent)))
        }
    }

    func testPreheldShortcutDoesNotToggleAnExistingHandsFreeTake() {
        let manager = makeManager(trigger: .control)
        manager.resumeRecording(mode: .persistent)
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl, .maskShift], timestampMs: 1_300, changedKeyCode: 59), [])
        XCTAssertEqual(manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_500), [])
        XCTAssertTrue(
            manager.modifierFlagsChangedOutputsForTesting(flags: .maskControl, timestampMs: 1_800).contains(
                .stopRecording))
    }

    func testPreheldReleaseDuringTakeIsAllowedButRepressInterrupts() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        for trigger in [HotkeyTrigger.control, left] {
            let manager = makeManager(trigger: trigger)
            // These events omit side bits. Left Control stays down through both timers.
            manager.setPhysicalKeyStateProviderForTesting { $0 == 59 }
            func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
            }
            _ = change(.maskShift, 56, 1_000)
            _ = change([.maskShift, .maskAlternate], 58, 1_050)
            _ = change([.maskShift, .maskAlternate, .maskControl], 59, 1_200)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
            XCTAssertEqual(change([.maskAlternate, .maskControl], 56, 1_700), [])
            XCTAssertTrue(change([.maskShift, .maskAlternate, .maskControl], 56, 1_800).contains(.cancelRecording))
            XCTAssertFalse(change([], 59, 1_900).contains(.stopRecording))
        }
    }

    func testAllCompanionsMustBeOldAndTypingStillDiscardsProvisionalTake() {
        let manager = makeManager(trigger: .control)
        func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
            manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
        }
        _ = change(.maskShift, 56, 1_000)
        _ = change([.maskShift, .maskAlternate], 58, 1_190)
        _ = change([.maskShift, .maskAlternate, .maskControl], 59, 1_200)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        _ = change(.maskShift, 59, 1_400)
        _ = change([.maskShift, .maskControl], 59, 1_600)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertTrue(
            manager.modifierKeyDownOutputsForTesting(keyCode: 8, timestampMs: 1_750)
                .contains(.discardRecording(showReadyPill: false)))
        XCTAssertFalse(change([], 59, 2_100).contains(.stopRecording))
    }

    func testPreheldShortPressDiscardsWithoutArmingEvenIfShiftReleasesFirst() {
        let manager = makeManager(trigger: .control)
        func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
            manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
        }
        _ = change(.maskShift, 56, 1_000)
        _ = change([.maskShift, .maskControl], 59, 1_100)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        manager.syncRecordingMode(.holdToTalk)
        XCTAssertEqual(change(.maskControl, 56, 1_250), [])
        let up = change([], 59, 1_300)
        XCTAssertTrue(up.contains(.discardRecording(showReadyPill: false)))
        XCTAssertFalse(up.contains(.showReadyForSecondTap))
        XCTAssertTrue(change(.maskControl, 59, 1_400).contains(.scheduleStartupDebounce(milliseconds: 100)))
    }

    func testDelayedShortModifierReleaseOverridesTimerConfirmationBeforeRepress() {
        for modified in [false, true] {
            let manager = makeManager(trigger: .control)
            let companion: CGEventFlags = modified ? .maskShift : []
            let held: CGEventFlags = [companion, .maskControl]
            func change(_ flags: CGEventFlags, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: 59)
            }
            if modified {
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: companion, timestampMs: 1_000, changedKeyCode: 56)
            }
            _ = change(held, 1_100)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            manager.syncRecordingMode(.holdToTalk)
            // The snapshot sees the second press before the first release reaches main.
            XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: held), [])
            XCTAssertEqual(
                change(companion, 1_499),
                [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: !modified)])
            let next = change(held, 1_510)
            if modified {
                XCTAssertTrue(next.contains(.scheduleStartupDebounce(milliseconds: 100)))
            } else {
                XCTAssertEqual(next, [.startRecording(mode: .persistent)])
            }
        }
    }

    func testDelayedCompanionReleaseKeepsOriginalReleaseWindow() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for trigger in [HotkeyTrigger.control, left] {
            for repressed in [false, true] {
                let manager = makeManager(trigger: trigger)
                func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                    manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
                }
                _ = change(.maskShift, 56, 1_000)
                _ = change([control, .maskShift], 59, 1_100)
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: []), [.scheduleHoldWindow(milliseconds: 100)])
                XCTAssertEqual(change(control, 56, 1_540), [])
                if repressed {
                    let again = change([control, .maskShift], 56, 1_545)
                    XCTAssertTrue(again.contains(.discardRecording(showReadyPill: false)))
                    XCTAssertEqual(change([], 59, 1_550), [])
                } else {
                    XCTAssertEqual(change([], 59, 1_550), [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording])
                }
            }
        }
    }

    func testQueuedCompanionReleasesDoNotRestoreTimerRevokedExemptions() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let leftOption = sideSpecificFlags(CGEventFlags.maskAlternate.rawValue, UInt64(NX_DEVICELALTKEYMASK))
        for (trigger, option) in [(HotkeyTrigger.control, CGEventFlags.maskAlternate), (left, leftOption)] {
            for repressed in [false, true] {
                let manager = makeManager(trigger: trigger)
                func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                    manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
                }
                _ = change([.maskShift, option], 56, 1_000)
                _ = change([control, .maskShift, option], 59, 1_100)
                XCTAssertEqual(
                    manager.startupDebounceElapsedForTesting(flags: control), [.startRecording(mode: .holdToTalk)])
                XCTAssertEqual(change([control, option], 56, 1_150), [])
                if repressed {
                    // Option-up was missed. A new Option-down must still interrupt.
                    let again = change([control, option], 58, 1_300)
                    XCTAssertTrue(again.contains(.discardRecording(showReadyPill: false)))
                } else {
                    XCTAssertEqual(change(control, 58, 1_160), [])
                    XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: control), [])
                    XCTAssertTrue(change([], 59, 1_600).contains(.stopRecording))
                }
            }
        }
    }

    func testBareTapReleasedBeforeStartupWaitsWithoutStartingCapture() {
        enum Outcome { case delivered, timeout, interference, typing, gap }
        for outcome in [Outcome.delivered, .timeout, .interference, .typing, .gap] {
            let manager = makeManager(trigger: .control)
            func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
            }
            let first = change(.maskControl, 59, 1_000)
            XCTAssertEqual(
                manager.startupDebounceElapsedForTesting(flags: []), [.scheduleHoldWindow(milliseconds: 100)])
            switch outcome {
            case .delivered: break
            case .timeout:
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: []), [.cancelStartupDebounce, .cancelHoldWindow])
            case .typing:
                _ = manager.modifierKeyDownOutputsForTesting(keyCode: 0, timestampMs: 1_080)
            case .interference:
                _ = change([.maskShift, .maskControl], 56, 1_080)
            case .gap:
                _ = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_110)
            }
            let up = change([], 59, 1_099)
            let second = change(.maskControl, 59, 1_150)
            if outcome == .delivered {
                XCTAssertEqual(up, [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap])
                XCTAssertTrue(second.contains(.startRecording(mode: .persistent)))
            } else {
                XCTAssertEqual(up, [])
                XCTAssertEqual(second, first)
            }
        }
    }

    func testBareModifierHoldWaitsForReleaseInFlight() {
        for interrupted in [false, true] {
            let manager = makeManager(trigger: .control)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: .maskControl, timestampMs: 1_100, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: []), [.scheduleHoldWindow(milliseconds: 100)])
            manager.syncRecordingMode(.holdToTalk)
            XCTAssertTrue(manager.hasProvisionalHoldRequiringContinuity)
            if interrupted {
                let gap = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_520)
                XCTAssertTrue(gap.contains(.discardRecording(showReadyPill: false)))
            }
            let release = manager.modifierFlagsChangedOutputsForTesting(
                flags: [], timestampMs: 1_500, changedKeyCode: 59)
            XCTAssertEqual(release, interrupted ? [] : [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording])
        }
    }

    func testGenericModifiedHoldInterruptsWhenOtherSideOfTargetIsAdded() {
        let manager = makeManager(trigger: .control)
        let left = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let both = left.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK)))
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [left, .maskShift], timestampMs: 1_100, changedKeyCode: 59)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        manager.syncRecordingMode(.holdToTalk)
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        let second = manager.modifierFlagsChangedOutputsForTesting(
            flags: [both, .maskShift], timestampMs: 1_600, changedKeyCode: 62)
        XCTAssertTrue(second.contains(.cancelRecording))
    }

    func testRecoveryPreservesInheritedCompanionBeforeCaptureOnlyForHoldOnlyMode() {
        let flags: CGEventFlags = [.maskControl, .maskShift]
        for mode in [HotkeyGestureController.Mode.doubleTapAndHold, .holdOnly] {
            for inherited in [true, false] {
                let manager = HotkeyManager(trigger: .control, gestureMode: mode, peerTriggers: [.shift])
                if inherited {
                    _ = manager.modifierFlagsChangedOutputsForTesting(
                        flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
                }
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: inherited ? flags : .maskControl, timestampMs: 1_100, changedKeyCode: 59)
                let recovery = manager.recoverFromDisabledTapForTesting(flags: flags, timestampMs: 1_150)
                if inherited && mode == .holdOnly {
                    XCTAssertEqual(recovery, [])
                    XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                } else {
                    // A new peer cannot excuse input before capture, and a shared
                    // modified press cannot reuse a deadline from before recovery.
                    XCTAssertEqual(recovery, [.cancelStartupDebounce, .cancelHoldWindow])
                    XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
                    XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
                }
            }
        }
    }

    func testRecoveryDiscardsInterruptedProvisionalTakeBeforeConfirmingOverdueHold() {
        let manager = makeManager(trigger: .control)
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskShift, .maskControl], timestampMs: 1_100, changedKeyCode: 59)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        manager.syncRecordingMode(.holdToTalk)
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskControl, timestampMs: 1_250, changedKeyCode: 56)
        let recovery = manager.recoverFromDisabledTapForTesting(
            flags: [.maskControl, .maskCommand], timestampMs: 1_600)
        XCTAssertEqual(recovery, [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_700), [])
    }

    func testRecoveryPreservesOriginalBareHoldTimerAndUndo() throws {
        for trigger in [HotkeyTrigger.control, .fromKeyCode(105)] {
            let manager = makeManager(trigger: trigger)
            defer { manager.stop() }
            let modifier = trigger == .control
            let flags: CGEventFlags = modifier ? .maskControl : []
            manager.setPhysicalFlagsProviderForTesting { flags }
            manager.processForTesting(
                type: modifier ? .flagsChanged : .keyDown, keyCode: modifier ? 59 : 105, flags: flags,
                timestampMs: 1_000)
            let deadline = try XCTUnwrap(manager.scheduledHoldTimerForTesting)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            for time: UInt64 in [1_150, 1_350] {
                XCTAssertEqual(
                    manager.recoverFromDisabledTapForTesting(
                        flags: flags, triggerKeyPressed: !modifier, timestampMs: time), [])
                XCTAssertTrue(manager.scheduledHoldTimerForTesting === deadline)
                XCTAssertFalse(deadline.isCancelled)
            }
            deadline.perform()
            var cancelled = false
            manager.onCancelRecording = { cancelled = true }
            manager.onDiscardRecording = { _ in XCTFail("Confirmed hold lost its Undo window") }
            manager.processForTesting(type: .keyDown, keyCode: 8, flags: flags, timestampMs: 1_600)
            XCTAssertTrue(cancelled)
        }
    }

    func testModifiedHoldWaitsForTimestampedReleaseInFlightAtDeadline() {
        let cases: [(UInt64, UInt16, HotkeyGestureController.Output)] = [
            (1_499, 59, .discardRecording(showReadyPill: false)),
            (1_550, 59, .stopRecording),
            (1_550, 56, .discardRecording(showReadyPill: false)),
        ]
        for (releaseMs, code, expected) in cases {
            let manager = makeManager(trigger: .control)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskShift, .maskControl], timestampMs: 1_100, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            // The session already sees Control up. Its event is still on the tap thread.
            XCTAssertEqual(
                manager.holdWindowElapsedForTesting(flags: .maskShift), [.scheduleHoldWindow(milliseconds: 100)])
            let release = manager.modifierFlagsChangedOutputsForTesting(
                flags: .maskShift, timestampMs: releaseMs, changedKeyCode: code)
            XCTAssertEqual(release, [.cancelStartupDebounce, .cancelHoldWindow, expected])
        }
    }

    func testModifiedHoldDeadlineCannotBeatAQueuedTapInterruption() {
        let manager = makeManager(trigger: .control)
        let held: CGEventFlags = [.maskControl, .maskShift]
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
        _ = manager.modifierFlagsChangedOutputsForTesting(flags: held, timestampMs: 1_100, changedKeyCode: 59)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        manager.syncRecordingMode(.holdToTalk)
        // The tap has reported a gap, but main has not processed it yet.
        let deadline = manager.holdWindowElapsedForTesting(flags: held, continuousDelivery: false)
        XCTAssertEqual(deadline, [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
        XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: held, timestampMs: 1_550), [])
        let release = manager.modifierFlagsChangedOutputsForTesting(
            flags: .maskShift, timestampMs: 1_600, changedKeyCode: 59)
        XCTAssertEqual(release, [])
    }

    func testModifiedPressTimersCheckForMissedReleaseBeforeRecovery() {
        for started in [false, true] {
            let manager = makeManager(trigger: .control)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskShift, .maskControl], timestampMs: 1_100, changedKeyCode: 59)
            if started {
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                manager.syncRecordingMode(.holdToTalk)
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: .maskShift), [.scheduleHoldWindow(milliseconds: 100)])
                // A re-press at timeout cannot qualify the original press.
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: [.maskShift, .maskControl]),
                    [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
            } else {
                XCTAssertEqual(
                    manager.startupDebounceElapsedForTesting(flags: .maskShift),
                    [.cancelStartupDebounce, .cancelHoldWindow])
                XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
            }
            XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_600), [])
        }
    }

    func testSideSpecificDeadlineWaitsForReleaseWhenOnlyGenericFlagsRemain() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for duration: UInt64 in [399, 400] {
            let manager = makeManager(trigger: left)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: control, timestampMs: 1_000, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(
                manager.holdWindowElapsedForTesting(flags: .maskControl), [.scheduleHoldWindow(milliseconds: 100)])
            let up = manager.modifierFlagsChangedOutputsForTesting(
                flags: [], timestampMs: 1_000 + duration, changedKeyCode: 59)
            XCTAssertTrue(up.contains(duration < 400 ? .discardRecording(showReadyPill: true) : .stopRecording))
        }
    }

    func testSideSpecificTimersRejectStaleGenericControlAfterLeftControlRelease() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for started in [false, true] {
            let manager = makeManager(trigger: left)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [control, .maskShift], timestampMs: 1_100, changedKeyCode: 59)
            let stale: CGEventFlags = [.maskControl, .maskShift]
            if started {
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: stale), [.scheduleHoldWindow(milliseconds: 100)])
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: stale),
                    [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
            } else {
                XCTAssertEqual(
                    manager.startupDebounceElapsedForTesting(flags: stale), [.cancelStartupDebounce, .cancelHoldWindow])
            }
            XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_600), [])
        }
    }

    func testGenericOnlyModifierTimerRequiresIndependentEvidenceOfTheConfiguredSide() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        for held in [false, true] {
            let manager = makeManager(trigger: left)
            manager.setPhysicalKeyStateProviderForTesting { held && $0 == 59 }
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: .maskControl, timestampMs: 1_000, changedKeyCode: 59)
            let start = manager.startupDebounceElapsedForTesting(flags: .maskControl)
            XCTAssertEqual(start.contains(.startRecording(mode: .holdToTalk)), held)
        }
    }

    func testRefreshProcessesQueuedInputOnlyUntilTheOwnerRelease() {
        enum Input { case typing, modifier, peer, afterRelease }
        for input in [Input.typing, .modifier, .peer, .afterRelease] {
            let peer = HotkeyTrigger(kind: .keyCode, modifierName: nil, keyCode: 15)
            let manager = HotkeyManager(trigger: .control, peerTriggers: [peer])
            let held: CGEventFlags = [.maskControl, .maskShift]
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 800, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: held, timestampMs: 1_000, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            switch input {
            case .typing: manager.queueKeyDownForTesting(code: 0, flags: held, timestampMs: 1_250)
            case .modifier:
                manager.queueModifierChangeForTesting(flags: [held, .maskCommand], code: 55, timestampMs: 1_250)
            case .peer: manager.queueKeyDownForTesting(code: 15, flags: held, timestampMs: 1_250)
            case .afterRelease: break
            }
            manager.queueModifierChangeForTesting(flags: .maskShift, code: 59, timestampMs: 1_450)
            manager.queueKeyDownForTesting(code: 0, flags: .maskShift, timestampMs: 1_460)
            switch (input, manager.stopForRefresh()) {
            case (.typing, .discard), (.modifier, .discard), (.peer, .stop), (.afterRelease, .stop): break
            default: XCTFail("Unexpected result for \(input)")
            }
        }
    }

    func testRefreshOrdersQueuedTapInterruptionsAndModifierReleases() {
        for gapFirst in [true, false] {
            let manager = makeManager(trigger: .control)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 800, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl, .maskShift], timestampMs: 1_000, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            manager.syncRecordingMode(.holdToTalk)
            XCTAssertTrue(manager.hasProvisionalHoldRequiringContinuity)
            if gapFirst { manager.queueTapInterruptionForTesting() }
            manager.queueModifierChangeForTesting(flags: .maskShift, code: 59, timestampMs: 1_400)
            if !gapFirst { manager.queueTapInterruptionForTesting() }
            switch (gapFirst, manager.stopForRefresh()) {
            case (true, .discard), (false, .stop): break
            default: XCTFail("Unexpected refresh decision for gapFirst=\(gapFirst)")
            }
        }
    }

    func testRefreshCannotTransferAPromotedHoldAfterRemappedRelease() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for trigger in [HotkeyTrigger.control, left] {
            for duration: UInt64 in [399, 400] {
                let manager = makeManager(trigger: trigger)
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: .maskShift, timestampMs: 800, changedKeyCode: 56)
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: [control, .maskShift], timestampMs: 1_000, changedKeyCode: 59)
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                manager.queueModifierChangeForTesting(flags: [], code: 55, timestampMs: 1_000 + duration)
                manager.queueModifierChangeForTesting(flags: control, code: 59, timestampMs: 1_405)
                XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: control), [])
                switch (duration, manager.stopForRefresh()) {
                case (399, .discard), (400, .stop): break
                default: XCTFail("The replacement must not inherit the original press")
                }
            }
        }
    }

    func testRefreshRequiresQueuedReleaseToIdentifyTheTrigger() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        for (trigger, code) in [(HotkeyTrigger.control, UInt16(56)), (left, 62)] {
            let manager = makeManager(trigger: trigger)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 800, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [control, .maskShift], timestampMs: 1_000, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            // The snapshot shows Control up, but only the other key's time is known.
            manager.queueModifierChangeForTesting(flags: [], code: code, timestampMs: 1_450)
            guard case .discard = manager.stopForRefresh() else {
                XCTFail("An unrelated event must not qualify a provisional hold")
                continue
            }
        }
    }

    func testHoldDeadlineWaitsForOwnerReleaseWhileOppositePeerIsDown() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let right = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 62)
        let owner = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let peer = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICERCTLKEYMASK))
        for companion in [CGEventFlags(), .maskShift] {
            for duration: UInt64 in [399, 400] {
                let manager = HotkeyManager(trigger: left, peerTriggers: [right])
                func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                    manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
                }
                if !companion.isEmpty { _ = change(companion, 56, 800) }
                _ = change([owner, companion], 59, 1_000)
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                if duration < 400 { XCTAssertEqual(change([owner, peer, companion], 62, 1_250), []) }
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: [peer, companion]),
                    [.scheduleHoldWindow(milliseconds: 100)])
                if duration >= 400 { XCTAssertEqual(change([owner, peer, companion], 62, 1_250), []) }
                let up = change([peer, companion], 59, 1_000 + duration)
                let discard = HotkeyGestureController.Output.discardRecording(showReadyPill: companion.isEmpty)
                XCTAssertTrue(up.contains(duration < 400 ? discard : .stopRecording))
            }
        }
    }

    func testModifiedHoldTimerRequiresTheTriggerEvenWhenOppositeSideIsAPeer() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let right = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 62)
        let owner = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let peer = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICERCTLKEYMASK))
        for held in [true, false] {
            let manager = HotkeyManager(trigger: left, peerTriggers: [right])
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(
                flags: [owner, .maskShift], timestampMs: 1_100, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            let timer = manager.holdWindowElapsedForTesting(flags: held ? [owner, peer] : peer)
            let release = manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_600)
            if held {
                XCTAssertEqual(timer, [])
                XCTAssertTrue(release.contains(.stopRecording))
            } else {
                XCTAssertEqual(timer, [.scheduleHoldWindow(milliseconds: 100)])
                XCTAssertTrue(release.contains(.discardRecording(showReadyPill: false)))
            }
        }
    }

    func testModifiedHoldTimerRemembersCompanionReleaseEvenIfBothEventsWereMissed() {
        let left = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let shift = sideSpecificFlags(CGEventFlags.maskShift.rawValue, leftShiftMask)
        let both: CGEventFlags = [control, shift]
        for trigger in [HotkeyTrigger.control, left] {
            for (startup, hold) in [(both, both), (control, control), (control, both)] {
                let manager = makeManager(trigger: trigger)
                _ = manager.modifierFlagsChangedOutputsForTesting(flags: shift, timestampMs: 1_000, changedKeyCode: 56)
                _ = manager.modifierFlagsChangedOutputsForTesting(flags: both, timestampMs: 1_100, changedKeyCode: 59)
                XCTAssertEqual(
                    manager.startupDebounceElapsedForTesting(flags: startup), [.startRecording(mode: .holdToTalk)])
                let confirmation = manager.holdWindowElapsedForTesting(flags: hold)
                if startup != hold {
                    XCTAssertTrue(confirmation.contains(.discardRecording(showReadyPill: false)))
                } else {
                    XCTAssertEqual(confirmation, [])
                    // A queued Shift-up may still arrive after the timer observed it.
                    XCTAssertEqual(
                        manager.modifierFlagsChangedOutputsForTesting(
                            flags: control, timestampMs: 1_550, changedKeyCode: 56), [])
                    let release = manager.modifierFlagsChangedOutputsForTesting(
                        flags: [], timestampMs: 1_600, changedKeyCode: 59)
                    XCTAssertTrue(release.contains(.stopRecording))
                }
            }
        }
    }

    func testRecoveryCannotConfirmAProvisionalModifiedHoldFromAnIdenticalSnapshot() {
        let flags: CGEventFlags = [.maskControl, .maskShift]
        for recoveryMs: UInt64 in [1_250, 1_500] {
            let manager = makeManager(trigger: .control)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: 1_100, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            manager.syncRecordingMode(.holdToTalk)
            // Control could have gone up and back down while the tap was disabled.
            let recovery = manager.recoverFromDisabledTapForTesting(flags: flags, timestampMs: recoveryMs)
            XCTAssertEqual(
                recovery, [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
            XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
            let release = manager.modifierFlagsChangedOutputsForTesting(
                flags: .maskShift, timestampMs: 1_600, changedKeyCode: 59)
            XCTAssertEqual(release, [])
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: 1_750, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        }
    }

    func testHoldTimerTracksInheritedShiftSeparatelyFromItsOppositePeer() {
        let peer = HotkeyTrigger(kind: .modifier, modifierName: "shift", keyCode: nil, modifierKeyCode: 60)
        let left = sideSpecificFlags(CGEventFlags.maskShift.rawValue, leftShiftMask)
        let right = sideSpecificFlags(CGEventFlags.maskShift.rawValue, rightShiftMask)
        let both: CGEventFlags = [left, right, .maskControl]
        for leftReleased in [false, true] {
            let manager = HotkeyManager(trigger: .control, peerTriggers: [peer])
            func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
            }
            _ = change(left, 56, 1_000)
            _ = change([left, .maskControl], 59, 1_100)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(change(both, 60, 1_300), [])
            // No left Shift release was delivered. Only the timer can see it.
            let snapshot: CGEventFlags = leftReleased ? [right, .maskControl] : both
            XCTAssertEqual(manager.holdWindowElapsedForTesting(flags: snapshot), [])
            if leftReleased {
                XCTAssertTrue(change(both, 56, 1_600).contains(.cancelRecording))
                XCTAssertFalse(change([left, right], 59, 1_700).contains(.stopRecording))
            } else {
                XCTAssertEqual(change([left, .maskControl], 60, 1_600), [])
                XCTAssertTrue(change(left, 59, 1_700).contains(.stopRecording))
            }
        }
    }

    func testModifiedHoldRecoveryDetectsSecondControlEvenIfReleasedFirst() {
        let manager = makeManager(trigger: .control)
        let left = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let both = left.union(CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK)))
        func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
            manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
        }
        _ = change(.maskShift, 56, 1_000)
        _ = change([left, .maskShift], 59, 1_100)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        manager.syncRecordingMode(.holdToTalk)
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        let recovery = manager.recoverFromDisabledTapForTesting(flags: [both, .maskShift], timestampMs: 1_600)
        XCTAssertEqual(recovery, [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording])
        XCTAssertEqual(change([left, .maskShift], 62, 1_700), [])
        XCTAssertEqual(change(.maskShift, 59, 1_800), [])
    }

    func testMissedModifiedReleasePreservesInterruptionAcrossRecoveries() {
        let flags: CGEventFlags = [.maskControl, .maskShift]
        for mode in [HotkeyGestureController.Mode.doubleTapAndHold, .holdOnly] {
            let manager = makeManager(trigger: .control, gestureMode: mode)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
            _ = manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: 1_100, changedKeyCode: 59)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            manager.syncRecordingMode(.holdToTalk)
            XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
            // The first snapshot sees Command join the hold. Both keys are up by the second.
            let recovery = manager.recoverFromDisabledTapForTesting(flags: [flags, .maskCommand], timestampMs: 1_600)
            XCTAssertEqual(recovery, [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording])
            XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: .maskShift, timestampMs: 1_700), [])
            XCTAssertEqual(manager.recoverFromDisabledTapForTesting(flags: [], timestampMs: 1_800), [])
        }
    }

    func testMissedModifiedReleaseRequiresConfirmedHoldAndCleanSnapshot() {
        let leftControl = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let control = sideSpecificFlags(CGEventFlags.maskControl.rawValue, UInt64(NX_DEVICELCTLKEYMASK))
        let cases: [(confirmed: Bool, flags: CGEventFlags, expected: HotkeyGestureController.Output)] = [
            (false, [], .discardRecording(showReadyPill: false)),
            (false, .maskCommand, .discardRecording(showReadyPill: false)),
            (true, .maskCommand, .cancelRecording),
            (true, .maskAlternate, .stopRecording),  // Configured peer.
            (true, [], .stopRecording),
        ]
        for trigger in [HotkeyTrigger.control, leftControl] {
            for (confirmed, flags, expected) in cases {
                let manager = HotkeyManager(trigger: trigger, peerTriggers: [.option])
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: .maskShift, timestampMs: 1_000, changedKeyCode: 56)
                _ = manager.modifierFlagsChangedOutputsForTesting(
                    flags: [control, .maskShift], timestampMs: 1_100, changedKeyCode: 59)
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                manager.syncRecordingMode(.holdToTalk)
                let shiftUp = manager.modifierFlagsChangedOutputsForTesting(
                    flags: control, timestampMs: 1_250, changedKeyCode: 56)
                XCTAssertEqual(shiftUp, [])
                if confirmed { XCTAssertEqual(manager.holdWindowElapsedForTesting(), []) }
                // The recovery timestamp cannot tell us when Control actually went up.
                let release = manager.recoverFromDisabledTapForTesting(flags: flags, timestampMs: 1_600)
                XCTAssertEqual(release, [.cancelStartupDebounce, .cancelHoldWindow, expected])
            }
        }
    }

    func testRecoveryIgnoresStaleSideBitAfterControlRelease() {
        let leftControl = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let manager = makeManager(trigger: leftControl)
        let staleSide = CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: [staleSide, .maskControl], timestampMs: 1_000, changedKeyCode: 59)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        let recovery = manager.recoverFromDisabledTapForTesting(flags: staleSide, timestampMs: 1_600)
        XCTAssertTrue(recovery.contains(.stopRecording))
    }

    func testPreheldLeftShiftAllowsOnlyConfiguredRightShiftPeerDuringTake() {
        let rightShift = HotkeyTrigger(kind: .modifier, modifierName: "shift", keyCode: nil, modifierKeyCode: 60)
        let left = sideSpecificFlags(CGEventFlags.maskShift.rawValue, leftShiftMask)
        let both = sideSpecificFlags(CGEventFlags.maskShift.rawValue, leftShiftMask, rightShiftMask)
        for hasPeer in [true, false] {
            let manager = HotkeyManager(trigger: .control, peerTriggers: hasPeer ? [rightShift] : [])
            func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
                manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
            }
            _ = change(left, 56, 1_000)
            _ = change([left, .maskControl], 59, 1_100)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
            let added = change([both, .maskControl], 60, 1_700)
            XCTAssertEqual(added.contains(.cancelRecording), !hasPeer)
            _ = change([left, .maskControl], 60, 1_800)
            XCTAssertEqual(change(left, 59, 1_900).contains(.stopRecording), hasPeer)
        }
    }

    func testPreheldModifiersSurviveTapRecoveryButCannotExcuseRemappedKey() {
        let manager = makeManager(trigger: .control)
        func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
            manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
        }
        _ = change(.maskShift, 56, 1_000)
        _ = change([.maskShift, .maskControl], 57, 1_100)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
        _ = change(.maskShift, 57, 1_250)
        _ = change([.maskShift, .maskControl], 59, 1_400)
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])
        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(flags: [.maskShift, .maskControl], timestampMs: 1_900), [])
        XCTAssertTrue(change(.maskShift, 59, 2_000).contains(.stopRecording))
    }

    func testGenericModifiersIgnoreSimultaneousChordAndAcceptNextBarePress() {
        let bindings: [(HotkeyTrigger, CGEventFlags)] = [
            (.control, .maskControl), (.option, .maskAlternate), (.shift, .maskShift), (.command, .maskCommand),
        ]
        for (trigger, bare) in bindings {
            let manager = makeManager(trigger: trigger)
            let hyper: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            XCTAssertEqual(
                manager.modifierFlagsChangedOutputsForTesting(flags: hyper, timestampMs: 1_000, changedKeyCode: 55),
                []
            )
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
            XCTAssertEqual(manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_500), [])

            XCTAssertEqual(
                manager.modifierFlagsChangedOutputsForTesting(flags: bare, timestampMs: 2_000),
                [
                    .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                    .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
                ]
            )
        }
    }

    func testSingleTapToggleDoesNotArmWhenAnotherModifierIsReleasedFirst() {
        let manager = makeManager(trigger: .control, gestureMode: .singleTapToggle)
        let sequence: [CGEventFlags] = [.maskShift, [.maskShift, .maskControl], .maskControl, []]
        for (index, flags) in sequence.enumerated() {
            XCTAssertEqual(manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: UInt64(index)), [])
        }
        XCTAssertEqual(manager.modifierFlagsChangedOutputsForTesting(flags: .maskControl, timestampMs: 500), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 550),
            [.startRecording(mode: .persistent)]
        )
    }

    func testReleasingCompanionCannotArmModifierWhenSideFirstBecomesKnown() {
        let leftControl = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let manager = makeManager(trigger: leftControl, gestureMode: .singleTapToggle)
        let left: CGEventFlags = [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))]
        let events: [(CGEventFlags, UInt16)] = [([.maskShift, .maskControl], 56), (left, 56), ([], 59)]
        for (index, event) in events.enumerated() {
            XCTAssertEqual(
                manager.modifierFlagsChangedOutputsForTesting(
                    flags: event.0, timestampMs: UInt64(index), changedKeyCode: event.1),
                []
            )
        }
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: left, timestampMs: 500, changedKeyCode: 59), [])
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 550, changedKeyCode: 59),
            [.startRecording(mode: .persistent)]
        )
    }

    func testSideSpecificLeftControlIgnoresSyntheticHyperChord() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let manager = makeManager(trigger: trigger)

        // Synthetic chord with generic flags only, unlike the captured Raycast event below.
        let outputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand],
            timestampMs: 1_000,
            changedKeyCode: 59
        )
        XCTAssertEqual(outputs, [])
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
    }

    func testSideSpecificLeftControlCancelsWhenSyntheticModifiersFollow() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskControl],
                timestampMs: 1_000,
                changedKeyCode: 59
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
        // Companion modifiers arrive without side bits or a usable keyCode.
        let outputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: [.maskControl, .maskAlternate, .maskShift, .maskCommand],
            timestampMs: 1_005,
            changedKeyCode: 57
        )
        XCTAssertTrue(outputs.contains(.cancelStartupDebounce))
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
    }

    func testSideSpecificLeftControlNotStuckAfterHyperReleaseOnOtherKey() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "control", keyCode: nil, modifierKeyCode: 59)
        let manager = makeManager(trigger: trigger)

        // Captured from Raycast Hyper: press and release both attributed to left command (55).
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: CGEventFlags(rawValue: 0x1e012b), timestampMs: 1_000, changedKeyCode: 55),
            []
        )
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_500, changedKeyCode: 55),
            []
        )

        // The next real left-control press must start the gesture right away.
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: CGEventFlags(rawValue: 0x40101), timestampMs: 3_000, changedKeyCode: 59),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testHoldOnlySideSpecificCommandCancelsBeforeStartupWhenUsedAsChord() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: trigger, gestureMode: .holdOnly)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000,
                changedKeyCode: 54
            ),
            [.scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs)]
        )
        XCTAssertEqual(
            manager.modifierKeyDownOutputsForTesting(keyCode: 8, timestampMs: 1_025),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
            ]
        )
        XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [])
    }

    func testSideSpecificRightOptionOnlyTriggersOnRightKey() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        // Right option pressed (keyCode 61) — should trigger
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    rightOptionMask
                ),
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testSideSpecificRightOptionIgnoresLeftKey() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        // Left option pressed (keyCode 58) — should NOT trigger
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask
                ),
                timestampMs: 1_000
            ),
            []
        )
    }

    func testSideSpecificRightOptionTapReleaseProducesTriggerReleased() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        // Press right option
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )

        // Release right option (within tap threshold)
        let outputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: [],
            timestampMs: 1_050
        )

        XCTAssertEqual(outputs, [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap])
    }

    func testSideSpecificOtherKeyInterruptsWhileHeld() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        // Press right option
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )

        // Left option pressed while right is held — should interrupt bare-tap
        let outputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                leftOptionMask,
                rightOptionMask
            ),
            timestampMs: 1_050
        )
        XCTAssertEqual(outputs, [.cancelStartupDebounce, .cancelHoldWindow] as [HotkeyGestureController.Output])
    }

    func testSideSpecificOppositeSideTapCancelsPendingSecondTap() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    rightOptionMask
                ),
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask
                ),
                timestampMs: 1_100
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_150
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    rightOptionMask
                ),
                timestampMs: 1_200
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testSideSpecificOppositeSideTapCancelsPendingSecondTapWhenSideFlagsAreMissing() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_000,
                changedKeyCode: 54
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050,
                changedKeyCode: 54
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_100,
                changedKeyCode: 55
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_150,
                changedKeyCode: 55
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskCommand],
                timestampMs: 1_200,
                changedKeyCode: 54
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testOppositeSideChordWithoutSideFlagsInterruptsDoubleTap() {
        let rightCommand = HotkeyTrigger(kind: .modifier, modifierName: "command", keyCode: nil, modifierKeyCode: 54)
        let manager = makeManager(trigger: rightCommand)
        func change(_ flags: CGEventFlags, _ code: UInt16, _ time: UInt64) -> [HotkeyGestureController.Output] {
            manager.modifierFlagsChangedOutputsForTesting(flags: flags, timestampMs: time, changedKeyCode: code)
        }

        let firstPress = change(.maskCommand, 54, 1_000)
        XCTAssertTrue(change([], 54, 1_050).contains(.showReadyForSecondTap))
        XCTAssertEqual(change([.maskCommand, .maskShift], 55, 1_100), [.cancelStartupDebounce, .cancelHoldWindow])
        XCTAssertEqual(change([], 55, 1_150), [])
        XCTAssertEqual(change(.maskCommand, 54, 1_200), firstPress)
    }

    func testSideSpecificRightOptionIgnoresPressWhenLeftOptionAlreadyHeld() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                leftOptionMask
            ),
            timestampMs: 1_000
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask,
                    rightOptionMask
                ),
                timestampMs: 1_050
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    leftOptionMask
                ),
                timestampMs: 1_100
            ),
            []
        )
    }

    func testSideSpecificRightOptionReleaseWhileHeldAtStartupDoesNotInvertState() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        manager.syncModifierPressedStateForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            )
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_000
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    rightOptionMask
                ),
                timestampMs: 1_050
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testSideSpecificRightOptionResyncAfterMissedReleaseAllowsNextPress() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )

        manager.syncModifierPressedStateForTesting(flags: [])

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    rightOptionMask
                ),
                timestampMs: 1_050
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testResetToIdleResyncsHeldSideSpecificModifierState() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )

        manager.resetToIdle(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            )
        )

        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskShift.rawValue,
                    rightOptionMask,
                    leftShiftMask
                ),
                timestampMs: 1_050
            ),
            []
        )
    }

    func testSideSpecificCapsLockDoesNotInterruptBareTap() {
        let trigger = HotkeyTrigger(kind: .modifier, modifierName: "option", keyCode: nil, modifierKeyCode: 61)
        let manager = makeManager(trigger: trigger)

        // Press right option
        _ = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask
            ),
            timestampMs: 1_000
        )

        // Caps Lock toggled (keyCode 57) while right option is held — should NOT interrupt
        let outputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                rightOptionMask,
                UInt64(CGEventFlags.maskAlphaShift.rawValue)
            ),
            timestampMs: 1_050
        )
        XCTAssertEqual(outputs, [])

        // Release right option — should still be treated as bare tap
        let releaseOutputs = manager.modifierFlagsChangedOutputsForTesting(
            flags: CGEventFlags(rawValue: UInt64(CGEventFlags.maskAlphaShift.rawValue)),
            timestampMs: 1_100
        )
        XCTAssertEqual(releaseOutputs, [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap])
    }

    func testGenericOptionStillTriggersOnEitherSide() {
        // Generic trigger (no modifierKeyCode) — both sides should work
        let manager = makeManager(trigger: .option)

        // Left option pressed
        XCTAssertEqual(
            manager.modifierFlagsChangedOutputsForTesting(
                flags: [.maskAlternate],
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    // MARK: - Modifier-Only Chord Detection

    func testModifierChordTapReleaseProducesReadyForSecondTap() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate],
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testModifierChordDoubleTapStartsPersistentRecording() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierChordFlagsChangedOutputsForTesting(
            flags: [.maskCommand, .maskAlternate],
            timestampMs: 1_000
        )
        _ = manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_050)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate],
                timestampMs: 1_100
            ),
            [.startRecording(mode: .persistent)]
        )
    }

    func testModifierChordHoldToTalkStopsOnRelease() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierChordFlagsChangedOutputsForTesting(
            flags: [.maskCommand, .maskAlternate],
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_450
            ),
            [
                .cancelStartupDebounce,
                .cancelHoldWindow,
                .stopRecording,
            ]
        )
    }

    func testModifierChordRegularKeyInterruptsBareTap() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierChordFlagsChangedOutputsForTesting(
            flags: [.maskCommand, .maskAlternate],
            timestampMs: 1_000
        )

        XCTAssertEqual(
            manager.modifierChordKeyDownOutputsForTesting(
                keyCode: 46,
                timestampMs: 1_025
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testModifierChordExtraModifierInterruptsBareTap() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierChordFlagsChangedOutputsForTesting(
            flags: [.maskCommand, .maskAlternate],
            timestampMs: 1_000
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate, .maskShift],
                timestampMs: 1_025
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow]
        )
    }

    func testModifierChordDoesNotStartAfterSupersetModifierIsReleased() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate, .maskShift],
                timestampMs: 1_000
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate],
                timestampMs: 1_025
            ),
            []
        )
        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_050),
            []
        )
    }

    func testSideSpecificModifierChordRequiresRecordedSides() {
        let trigger = HotkeyTrigger.modifierChord(
            components: [
                .init(modifierName: "option", keyCode: 61),
                .init(modifierName: "command", keyCode: 54),
            ]
        )
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskCommand.rawValue,
                    rightOptionMask,
                    rightCommandMask
                ),
                timestampMs: 1_000
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_050
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .showReadyForSecondTap]
        )
    }

    func testSideSpecificSameModifierChordRequiresBothRecordedSides() {
        let trigger = HotkeyTrigger.modifierChord(
            components: [
                .init(modifierName: "shift", keyCode: 56),
                .init(modifierName: "shift", keyCode: 60),
            ]
        )
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskShift.rawValue,
                    leftShiftMask
                ),
                timestampMs: 1_000
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskShift.rawValue,
                    leftShiftMask,
                    rightShiftMask
                ),
                timestampMs: 1_025
            ),
            [
                .scheduleStartupDebounce(milliseconds: FnKeyStateMachine.defaultStartupDebounceMs),
                .scheduleHoldWindow(milliseconds: FnKeyStateMachine.defaultTapThresholdMs),
            ]
        )
    }

    func testSideSpecificModifierChordIgnoresOppositeSides() {
        let trigger = HotkeyTrigger.modifierChord(
            components: [
                .init(modifierName: "option", keyCode: 61),
                .init(modifierName: "command", keyCode: 54),
            ]
        )
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskCommand.rawValue,
                    leftOptionMask,
                    leftCommandMask
                ),
                timestampMs: 1_000
            ),
            []
        )
    }

    func testSideSpecificModifierChordDoesNotStartAfterOppositeSideIsReleased() {
        let trigger = HotkeyTrigger.modifierChord(
            components: [
                .init(modifierName: "option", keyCode: 61),
                .init(modifierName: "command", keyCode: 54),
            ]
        )
        let manager = makeManager(trigger: trigger)

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskCommand.rawValue,
                    leftOptionMask,
                    rightOptionMask,
                    rightCommandMask
                ),
                timestampMs: 1_000
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskCommand.rawValue,
                    rightOptionMask,
                    rightCommandMask
                ),
                timestampMs: 1_025
            ),
            []
        )

        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_050),
            []
        )
    }

    func testModifierChordDeadlineWaitsForTheFirstRequiredRelease() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        for duration: UInt64 in [399, 400] {
            let manager = makeManager(trigger: trigger)
            _ = manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [.maskCommand, .maskAlternate], timestampMs: 1_000)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(
                manager.holdWindowElapsedForTesting(flags: .maskCommand), [.scheduleHoldWindow(milliseconds: 100)])
            let up = manager.modifierChordFlagsChangedOutputsForTesting(
                flags: .maskCommand, timestampMs: 1_000 + duration)
            XCTAssertTrue(up.contains(duration < 400 ? .discardRecording(showReadyPill: true) : .stopRecording))
            XCTAssertEqual(manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_600), [])
        }
    }

    func testChordReleaseWindowRequiresCleanMatchingInputDuringRefresh() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        for code: UInt16 in [58, 56, 55] {
            for interrupted in [false, true] {
                let manager = makeManager(trigger: trigger)
                _ = manager.modifierChordFlagsChangedOutputsForTesting(
                    flags: [.maskCommand, .maskAlternate], timestampMs: 1_000)
                XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                XCTAssertEqual(
                    manager.holdWindowElapsedForTesting(flags: .maskCommand), [.scheduleHoldWindow(milliseconds: 100)])
                manager.syncRecordingMode(.holdToTalk)
                if interrupted { manager.queueTapInterruptionForTesting() }
                manager.queueModifierChangeForTesting(flags: .maskCommand, code: code, timestampMs: 1_400)
                switch (code == 58 && !interrupted, manager.stopForRefresh()) {
                case (true, .stop), (false, .discard): break
                default: XCTFail("Only the released Option key can settle this hold")
                }
            }
        }
    }

    func testModifierChordTimersRequireTheWholeChordAndRespectHeldPeers() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let chord: CGEventFlags = [.maskCommand, .maskAlternate]
        for started in [false, true] {
            for flags: CGEventFlags in [.maskCommand, [chord, .maskControl], [chord, .maskShift]] {
                let manager = HotkeyManager(trigger: trigger, peerTriggers: [.shift])
                _ = manager.modifierChordFlagsChangedOutputsForTesting(flags: chord, timestampMs: 1_000)
                if started {
                    XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
                    let hold = manager.holdWindowElapsedForTesting(flags: flags)
                    if flags.contains(.maskShift) {
                        XCTAssertEqual(hold, [])
                        let release = manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_600)
                        XCTAssertTrue(release.contains(.stopRecording))
                        continue
                    }
                    if flags == .maskCommand {
                        XCTAssertEqual(hold, [.scheduleHoldWindow(milliseconds: 100)])
                        let timeout = manager.holdWindowElapsedForTesting(flags: chord)
                        XCTAssertTrue(timeout.contains(.discardRecording(showReadyPill: false)))
                    } else {
                        XCTAssertEqual(
                            hold, [.cancelStartupDebounce, .cancelHoldWindow, .discardRecording(showReadyPill: false)])
                    }
                } else {
                    XCTAssertEqual(
                        manager.startupDebounceElapsedForTesting(flags: flags),
                        [.cancelStartupDebounce, .cancelHoldWindow])
                }
                XCTAssertEqual(manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_600), [])
            }
        }
    }

    func testMissedModifierChordReleasePreservesInterruptionAcrossRecoveries() {
        let trigger = HotkeyTrigger.modifierChord(modifiers: ["command", "option"])
        let chord: CGEventFlags = [.maskCommand, .maskAlternate]
        for interrupted in [false, true] {
            let manager = makeManager(trigger: trigger)
            _ = manager.modifierChordFlagsChangedOutputsForTesting(flags: chord, timestampMs: 1_000)
            XCTAssertEqual(manager.startupDebounceElapsedForTesting(), [.startRecording(mode: .holdToTalk)])
            XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

            // Shift is visible only in the first snapshot. The second sees Option up.
            let held: CGEventFlags = interrupted ? [chord, .maskShift] : chord
            let recovery = manager.recoverFromDisabledTapForTesting(flags: held, timestampMs: 1_500)
            let release = manager.recoverFromDisabledTapForTesting(flags: .maskCommand, timestampMs: 1_600)
            XCTAssertEqual(recovery, interrupted ? [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording] : [])
            XCTAssertEqual(release, interrupted ? [] : [.cancelStartupDebounce, .cancelHoldWindow, .stopRecording])
            XCTAssertEqual(manager.modifierChordFlagsChangedOutputsForTesting(flags: [], timestampMs: 1_700), [])
        }
    }

    func testTapRecoveryDuringSideSpecificModifierChordHoldWithOppositeSideCancelsImmediately() {
        let trigger = HotkeyTrigger.modifierChord(
            components: [
                .init(modifierName: "option", keyCode: 61),
                .init(modifierName: "command", keyCode: 54),
            ]
        )
        let manager = makeManager(trigger: trigger)

        _ = manager.modifierChordFlagsChangedOutputsForTesting(
            flags: sideSpecificFlags(
                CGEventFlags.maskAlternate.rawValue,
                CGEventFlags.maskCommand.rawValue,
                rightOptionMask,
                rightCommandMask
            ),
            timestampMs: 1_000
        )
        XCTAssertEqual(
            manager.startupDebounceElapsedForTesting(),
            [.startRecording(mode: .holdToTalk)]
        )
        XCTAssertEqual(manager.holdWindowElapsedForTesting(), [])

        XCTAssertEqual(
            manager.recoverFromDisabledTapForTesting(
                flags: sideSpecificFlags(
                    CGEventFlags.maskAlternate.rawValue,
                    CGEventFlags.maskCommand.rawValue,
                    leftOptionMask,
                    rightOptionMask,
                    rightCommandMask
                ),
                timestampMs: 1_200
            ),
            [.cancelStartupDebounce, .cancelHoldWindow, .cancelRecording]
        )
        XCTAssertEqual(
            manager.modifierChordFlagsChangedOutputsForTesting(
                flags: [],
                timestampMs: 1_300
            ),
            []
        )
    }
}
