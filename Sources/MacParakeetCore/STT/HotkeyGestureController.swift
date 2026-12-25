import Foundation

/// Pure controller for hotkey gesture flow.
/// Owns gesture semantics and timer directives, but no OS event-tap wiring.
public final class HotkeyGestureController {
    public enum Mode: Equatable, Sendable {
        case doubleTapAndHold
        case doubleTapOnly
        case holdOnly
        case singleTapToggle
    }

    public enum Output: Equatable, Sendable {
        case startRecording(mode: FnKeyStateMachine.RecordingMode)
        case stopRecording
        case cancelRecording
        case discardRecording(showReadyPill: Bool)
        case showReadyForSecondTap
        case escapeWhileIdle
        case scheduleStartupDebounce(milliseconds: Int)
        case scheduleHoldWindow(milliseconds: Int)
        case cancelStartupDebounce
        case cancelHoldWindow
    }

    public let tapThresholdMs: Int
    public let startupDebounceMs: Int

    private enum HoldOnlyState: Equatable {
        case idle
        case pressed
        case active
        case cancelWindow
        case blocked
    }

    private enum SingleTapState: Equatable {
        case idle
        case active
        case cancelWindow
        case blocked
    }

    private let mode: Mode
    private let stateMachine: FnKeyStateMachine
    private var holdOnlyState: HoldOnlyState = .idle
    private var singleTapState: SingleTapState = .idle

    /// True while a trigger press is still being evaluated (pressed once, not yet
    /// resolved into a tap, hold, or double-tap) — i.e. a recording start may be
    /// armed but has not fired. Used to avoid dropping that pending start when a
    /// CGEvent-tap recovery happens mid-gesture while the trigger is still held.
    public var hasPendingTriggerPress: Bool {
        switch mode {
        case .holdOnly:
            return holdOnlyState == .pressed
        case .doubleTapAndHold, .doubleTapOnly:
            return stateMachine.state == .waitingForSecondTap
        case .singleTapToggle:
            return false
        }
    }

    private var suppressedUntilReset = false

    public init(
        mode: Mode = .doubleTapAndHold,
        tapThresholdMs: Int = FnKeyStateMachine.defaultTapThresholdMs,
        startupDebounceMs: Int = FnKeyStateMachine.defaultStartupDebounceMs
    ) {
        let clampedTapThreshold = FnKeyStateMachine.clampTapThresholdMs(tapThresholdMs)
        self.mode = mode
        self.tapThresholdMs = clampedTapThreshold
        self.startupDebounceMs = min(clampedTapThreshold, max(0, startupDebounceMs))
        self.stateMachine = FnKeyStateMachine(tapThresholdMs: clampedTapThreshold)
    }

    public func triggerPressed(timestampMs: UInt64) -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .holdOnly {
            switch holdOnlyState {
            case .idle:
                holdOnlyState = .pressed
                return [.scheduleStartupDebounce(milliseconds: startupDebounceMs)]
            case .cancelWindow, .blocked:
                holdOnlyState = .blocked
                return []
            case .pressed, .active:
                return []
            }
        }

        if mode == .singleTapToggle {
            switch singleTapState {
            case .idle:
                singleTapState = .active
                return [.startRecording(mode: .persistent)]
            case .active:
                singleTapState = .idle
                return [.stopRecording]
            case .cancelWindow, .blocked:
                singleTapState = .blocked
                return []
            }
        }

        let action = stateMachine.fnDown(timestampMs: timestampMs)
        var results = outputs(for: action)
        if mode == .doubleTapAndHold, action == .none, stateMachine.state == .waitingForSecondTap {
            results.append(.scheduleStartupDebounce(milliseconds: startupDebounceMs))
            results.append(.scheduleHoldWindow(milliseconds: tapThresholdMs))
        }
        return results
    }

    public func modifierReleased(timestampMs: UInt64, modifiedSince: UInt64?) -> [Output] {
        guard mode == .doubleTapAndHold else { return triggerReleased(timestampMs: timestampMs) }
        guard !suppressedUntilReset else { return [] }
        let action = stateMachine.sharedModifierUp(timestampMs: timestampMs, modifiedSince: modifiedSince)
        return releaseOutputs(for: action)
    }

    public func triggerReleased(timestampMs: UInt64) -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .holdOnly {
            var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]
            switch holdOnlyState {
            case .pressed:
                holdOnlyState = .idle
            case .active:
                holdOnlyState = .idle
                results.append(.stopRecording)
            case .blocked:
                holdOnlyState = .cancelWindow
            case .idle, .cancelWindow:
                break
            }
            return results
        }

        if mode == .singleTapToggle {
            return []
        }

        return releaseOutputs(for: stateMachine.fnUp(timestampMs: timestampMs))
    }

    private func releaseOutputs(for action: FnKeyStateMachine.Action) -> [Output] {
        var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]
        results.append(contentsOf: outputs(for: action))
        if action == .none, stateMachine.state == .waitingForSecondTap {
            results.append(.showReadyForSecondTap)
        }
        return results
    }

    public func nonBareTriggerReleased() -> [Output] {
        guard !suppressedUntilReset else { return [] }

        var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]

        if mode == .holdOnly {
            switch holdOnlyState {
            case .pressed:
                holdOnlyState = .idle
            case .active:
                holdOnlyState = .idle
                results.append(.cancelRecording)
            case .blocked:
                holdOnlyState = .cancelWindow
            case .idle, .cancelWindow:
                break
            }
            return results
        }

        if mode == .singleTapToggle {
            return []
        }

        switch stateMachine.state {
        case .holdToTalk:
            // Non-bare releases bypass outputs(for:) so the hotkey returns to idle
            // immediately before we propagate the explicit cancel side effect.
            stateMachine.reset()
            results.append(.cancelRecording)
        case .waitingForSecondTap:
            results.append(contentsOf: outputs(for: stateMachine.interruptWaitingForSecondTap()))
        default:
            break
        }

        return results
    }

    public func interrupted() -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .holdOnly {
            return nonBareTriggerReleased()
        }

        if mode == .singleTapToggle {
            return []
        }

        var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]
        switch stateMachine.state {
        case .waitingForSecondTap:
            results.append(contentsOf: outputs(for: stateMachine.interruptWaitingForSecondTap()))
            return results
        case .holdToTalk:
            stateMachine.reset()
            results.append(.cancelRecording)
            return results
        default:
            return []
        }
    }

    public func escapePressed() -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .holdOnly {
            var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]
            switch holdOnlyState {
            case .pressed:
                holdOnlyState = .idle
            case .active:
                holdOnlyState = .cancelWindow
                results.append(.cancelRecording)
            case .cancelWindow, .blocked:
                holdOnlyState = .idle
                results.append(.cancelRecording)
            case .idle:
                return [.escapeWhileIdle]
            }
            return results
        }

        if mode == .singleTapToggle {
            switch singleTapState {
            case .active:
                singleTapState = .cancelWindow
                return [.cancelRecording]
            case .cancelWindow, .blocked:
                singleTapState = .idle
                return [.cancelRecording]
            case .idle:
                return [.escapeWhileIdle]
            }
        }

        let wasWaitingForSecondTap = stateMachine.state == .waitingForSecondTap
        let action = stateMachine.escapePressed()

        if action == .none {
            if wasWaitingForSecondTap {
                stateMachine.reset()
                return [.cancelStartupDebounce, .cancelHoldWindow]
            }
            return [.escapeWhileIdle]
        }

        var results: [Output] = [.cancelStartupDebounce, .cancelHoldWindow]
        results.append(contentsOf: outputs(for: action))
        return results
    }

    /// Escape seen by a controller that does not own the current take. Clears a
    /// pending first press and leaves live-take and cancel-window state alone.
    public func escapePressedWithoutOwnership() -> [Output] {
        guard !suppressedUntilReset, hasPendingTriggerPress else { return [] }

        if mode == .holdOnly {
            holdOnlyState = .idle
        } else {
            stateMachine.reset()
        }
        return [.cancelStartupDebounce, .cancelHoldWindow]
    }

    public func startupDebounceElapsed() -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .doubleTapOnly { return [] }
        if mode == .singleTapToggle { return [] }
        if mode == .holdOnly {
            guard holdOnlyState == .pressed else { return [] }
            holdOnlyState = .active
            return [.startRecording(mode: .holdToTalk)]
        }
        return outputs(for: stateMachine.startupTimerFired())
    }

    public func holdWindowElapsed() -> [Output] {
        guard !suppressedUntilReset else { return [] }

        if mode == .doubleTapOnly { return [] }
        if mode == .singleTapToggle { return [] }
        if mode == .holdOnly { return [] }
        return outputs(for: stateMachine.holdTimerFired())
    }

    public func suppressUntilReset() {
        suppressedUntilReset = true
        holdOnlyState = .idle
        singleTapState = .idle
        stateMachine.reset()
    }

    public func notifyCancelledByUI() {
        // The dictation flow resets all managers when the cancel window exits.
        // Until then, every dictation trigger stays blocked, even if it did not
        // start the recording that was cancelled.
        suppressedUntilReset = false
        if mode == .holdOnly {
            holdOnlyState = .cancelWindow
            return
        }
        if mode == .singleTapToggle {
            singleTapState = .cancelWindow
            return
        }
        stateMachine.blockUntilReset()
    }

    public func resumeRecording(mode: FnKeyStateMachine.RecordingMode) {
        suppressedUntilReset = false
        if self.mode == .holdOnly {
            holdOnlyState = mode == .holdToTalk ? .active : .idle
            return
        }
        if self.mode == .singleTapToggle {
            singleTapState = mode == .persistent ? .active : .idle
            return
        }
        stateMachine.resumeRecording(mode: mode)
    }

    public func reset() {
        suppressedUntilReset = false
        holdOnlyState = .idle
        singleTapState = .idle
        stateMachine.reset()
    }

    private func outputs(for action: FnKeyStateMachine.Action) -> [Output] {
        switch action {
        case .none:
            return []
        case .startRecording(let mode):
            return [.startRecording(mode: mode)]
        case .stopRecording:
            return [.stopRecording]
        case .cancelRecording:
            return [.cancelRecording]
        case .discardRecording(let showReadyPill):
            return [.discardRecording(showReadyPill: showReadyPill)]
        }
    }
}
