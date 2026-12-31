import Cocoa
import CoreGraphics
import Foundation
import MacParakeetCore
import OSLog

/// Manages system-wide hotkey detection via CGEvent tap.
/// Supports any single key as trigger: modifier keys (Fn, Control, Option, Shift, Command)
/// or regular key codes (F13, End, Home, etc.). See ADR-009.
/// Requires Accessibility permission.
public final class HotkeyManager {
    private static let logger = Logger(subsystem: "com.macparakeet.app", category: "HotkeyManager")

    public var onStartRecording: ((FnKeyStateMachine.RecordingMode) -> Void)?
    public var onStopRecording: (() -> Void)?
    public var onCancelRecording: (() -> Void)?
    public var onDiscardRecording: ((Bool) -> Void)?
    public var onReadyForSecondTap: (() -> Void)?
    /// Hold-to-talk release with a stop tail: recording continues for the
    /// tail, then `onStopRecording` fires. Lets the UI answer the release now.
    public var onStopPending: (() -> Void)?
    /// A pending stop tail was abandoned before `onStopRecording` fired.
    public var onStopPendingCancelled: (() -> Void)?
    public var onEscapeWhileIdle: (() -> Void)?
    /// When false, a live take ignores Escape so the key reaches other apps.
    /// Pending gestures that have not started a take still clear, and an idle
    /// overlay still dismisses. Read on the main thread while processing a
    /// forwarded Escape; Escape itself is never consumed.
    public var shouldCancelOnEscape: () -> Bool = { true }
    /// Multiple taps see the same Escape. Only one may dispatch shared flow effects.
    var shouldDispatchEscape: () -> Bool = { true }

    private let gestureController: HotkeyGestureController
    private let trigger: HotkeyTrigger
    private let gestureMode: HotkeyGestureController.Mode
    private let holdToTalkStopTailMs: Int
    private let targetMask: CGEventFlags?
    public let tapThresholdMs: Int
    /// The tap runs on `EventTapThread`. It decides what to consume there and
    /// forwards each event here, to the main thread, for gesture processing
    /// (#1142). All state below is main-thread only.
    private var backgroundTap: BackgroundEventTap?
    private var tapRelay: HotkeyTapRelay?
    /// Bumped on every start and stop so events forwarded by an earlier tap
    /// are dropped instead of driving the current session.
    private var tapGeneration: UInt64 = 0
    private var processedInterruptions: UInt64 = 0
    /// Mirrors the tap-thread filter for the `…ForTesting` decision seams.
    private var testingTapFilter: HotkeyTapFilter
    private var startupTimer: DispatchWorkItem?
    private var holdTimer: DispatchWorkItem?
    private var stopTailTimer: DispatchWorkItem?
    /// Edge detection: was the target modifier pressed in the previous event?
    private var targetModifierWasPressed = false
    /// Previous modifier flags snapshot for deriving side-specific transitions from flagsChanged.
    private var previousModifierFlags: CGEventFlags = []
    private var preheld = PreheldModifiers()
    /// True when the current modifier press is actively driving the gesture state machine.
    private var targetModifierGestureIsActive = false
    /// Edge detection for keyCode triggers: true while the trigger key is physically held.
    private var triggerKeyIsPressed = false
    /// Chord triggers: this physical press already accepted or rejected the chord.
    /// Auto-repeats keep that decision until key-up.
    private var chordKeyDownSettled = false
    /// For chord triggers: true after a required modifier was released while the key was still held.
    /// Prevents double fnUp when the key is subsequently released.
    private var chordModifierReleased = false
    private var modifierChordRequiredWasPressed = false
    private var modifierChordGestureIsActive = false
    private var modifierChordBlockedUntilRelease = false
    private var activeRecordingMode: FnKeyStateMachine.RecordingMode? {
        didSet {
            if activeRecordingMode != .holdToTalk { claimedPeerKeyCodes.removeAll() }
        }
    }

    /// The other accepted dictation shortcuts. While this manager owns a held
    /// take their input is not typing, so it does not interrupt the take.
    private let peerInput: HotkeyPeerInputPolicy
    /// Peer-owned keys this held take let through, until their keyUp. A chord's
    /// modifiers can release before its terminal key does.
    private var claimedPeerKeyCodes: Set<UInt16> = []

    /// Passive ledger for ordinary virtual key codes. The canonical macOS
    /// keyboard range is 0...127; Fn's synthetic 179 is deliberately excluded.
    private static let ordinaryKeyCodeRange: ClosedRange<UInt16> = 0...127
    /// Caps Lock latch is reported as key 57 still down by
    /// `CGEventSource.keyState`. That is not a held key. Transitions are
    /// observed via flagsChanged keyCode 57 + alphaShift delta.
    private static let capsLockKeyCode: UInt16 = 57
    private var pressedNonFnKeyCodes: Set<UInt16> = []
    /// Keys whose most recent event seen by the tap was a keyUp. The
    /// HID key-state snapshot can report a key as held forever when some
    /// app posted a keyDown without its keyUp at the HID entry point. An
    /// unmarked release the tap saw overrides the snapshot. Cleared whenever
    /// the tap may have missed events.
    private var releaseObservedKeyCodes: Set<UInt16> = []
    /// Keep peer/custom-trigger recovery on its existing session semantics.
    private var sessionKeyStateProvider: (UInt16) -> Bool
    /// Our keyboard output is posted downstream of HID (#1286). A stale
    /// session key must not veto bare Fn, including after listener restart.
    private var passiveFnKeyStateProvider: (UInt16) -> Bool = {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0))
    }
    private var physicalFlagsProvider: () -> CGEventFlags = {
        CGEventSource.flagsState(.combinedSessionState)
    }

    /// Bare-tap filtering: true until another physical key or modifier transition is observed.
    private var bareTap = true

    /// Mask of the 4 relevant modifier bits (⌃⌥⇧⌘) for chord matching.
    static let relevantModifierBits: UInt64 = HotkeyTrigger.relevantModifierBits

    /// Required modifier flags for `.chord` triggers, precomputed from `trigger.chordEventFlags`.
    private let requiredChordFlags: UInt64

    public init(
        trigger: HotkeyTrigger = .fn,
        gestureMode: HotkeyGestureController.Mode = .doubleTapAndHold,
        tapThresholdMs: Int = FnKeyStateMachine.defaultTapThresholdMs,
        startupDebounceMs: Int = FnKeyStateMachine.defaultStartupDebounceMs,
        holdToTalkStopTailMs: Int = 0,
        peerTriggers: [HotkeyTrigger] = []
    ) {
        self.trigger = trigger
        self.gestureMode = gestureMode
        self.peerInput = HotkeyPeerInputPolicy(peers: peerTriggers)
        self.holdToTalkStopTailMs = max(0, holdToTalkStopTailMs)
        self.gestureController = HotkeyGestureController(
            mode: gestureMode,
            tapThresholdMs: tapThresholdMs,
            startupDebounceMs: startupDebounceMs
        )
        self.tapThresholdMs = self.gestureController.tapThresholdMs
        self.targetMask = trigger.kind == .modifier ? ModifierKeyMatcher.mask(for: trigger.modifierName) : nil
        self.requiredChordFlags = trigger.chordEventFlags
        self.testingTapFilter = HotkeyTapFilter(trigger: trigger)
        self.sessionKeyStateProvider = { keyCode in
            CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
        }
    }

    /// The built-in bare-Fn gesture is observational only. A listen-only tap
    /// cannot consume or rewrite the physical Fn event (or any cancellation
    /// event observed while Fn is held). Configurable non-Fn triggers retain
    /// their established active-tap behavior.
    static func eventTapOptions(for trigger: HotkeyTrigger) -> CGEventTapOptions {
        trigger == .fn ? .listenOnly : .defaultTap
    }

    static func eventMask(
        for trigger: HotkeyTrigger,
        peerInput: HotkeyPeerInputPolicy = .none
    ) -> CGEventMask {
        var mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
        if trigger == .fn || trigger.kind == .keyCode || trigger.kind == .chord || peerInput.claimsKeys {
            mask |= (1 << CGEventType.keyUp.rawValue)
        }
        return mask
    }

    deinit {
        backgroundTap?.stop()
        startupTimer?.cancel()
        holdTimer?.cancel()
        stopTailTimer?.cancel()
    }

    /// Start listening for key events. Requires Accessibility permission.
    public func start() -> Bool {
        guard installEventTap() else { return false }
        reconcileKeyboardState()
        return true
    }

    func installEventTap() -> Bool {
        // Guard against double-start: stop existing tap to prevent leaking it
        if backgroundTap != nil { stop() }

        tapGeneration &+= 1
        let relay = HotkeyTapRelay(manager: self, generation: tapGeneration, trigger: trigger)
        guard let tap = BackgroundEventTap.start(
            options: Self.eventTapOptions(for: trigger),
            eventsOfInterest: Self.eventMask(for: trigger, peerInput: peerInput),
            handler: { type, event in relay.handle(type: type, event: event) }
        ) else {
            // Log the trust state so logs distinguish "permission not granted"
            // from a generic system error. AXIsProcessTrusted is read-only and
            // doesn't trigger a permission prompt (we pass `nil` options).
            let isTrusted = AXIsProcessTrusted()
            Self.logger.error(
                "hotkey_tap_create_failed accessibility_trusted=\(isTrusted, privacy: .public)"
            )
            return false
        }

        backgroundTap = tap
        tapRelay = relay
        processedInterruptions = 0
        return true
    }

    func reconcileKeyboardState() {
        recoverFromDisabledTap()
    }

    /// Stop listening for key events
    public func stop() {
        backgroundTap?.stop()
        backgroundTap = nil
        tapRelay = nil
        tapGeneration &+= 1
        startupTimer?.cancel()
        holdTimer?.cancel()
        cancelStopTailTimer()
        targetModifierWasPressed = false
        previousModifierFlags = []
        preheld = PreheldModifiers()
        targetModifierGestureIsActive = false
        triggerKeyIsPressed = false
        chordKeyDownSettled = false
        chordModifierReleased = false
        modifierChordRequiredWasPressed = false
        modifierChordGestureIsActive = false
        modifierChordBlockedUntilRelease = false
        activeRecordingMode = nil
        pressedNonFnKeyCodes.removeAll(keepingCapacity: true)
        releaseObservedKeyCodes.removeAll(keepingCapacity: true)
        bareTap = true
        gestureController.reset()
        testingTapFilter = HotkeyTapFilter(trigger: trigger)
    }

    var runLoopSourceForTesting: CFRunLoopSource? {
        backgroundTap?.runLoopSourceForTesting
    }

    // MARK: - Private

    fileprivate func isCurrentTap(_ generation: UInt64) -> Bool {
        backgroundTap != nil && generation == tapGeneration
    }

    /// Main-thread processing of an event the tap thread already let through
    /// or consumed.
    fileprivate func process(_ tapEvent: HotkeyTapEvent) {
        switch tapEvent {
        case .tapReenabled:
            processedInterruptions &+= 1
            // macOS disabled the tap (slow callback or secure input) and the
            // tap thread re-enabled it; resync with the physical key state.
            AudioCaptureDiagnostics.append(
                "dictation_hotkey_tap_reenabled mode=\(diagnosticMode(activeRecordingMode))"
            )
            recoverFromDisabledTap()
        case .key(let event):
            process(event)
        }
    }

    private func process(_ event: KeyEventSnapshot) {
        switch trigger.kind {
        case .disabled:
            return
        case .modifier, .modifierChord:
            handleModifierEvent(event)
        case .keyCode:
            handleKeyCodeEvent(event)
        case .chord:
            handleChordEvent(event)
        }
    }

    // MARK: - Modifier Trigger Path (existing behavior)

    private func handleModifierEvent(_ event: KeyEventSnapshot) {
        handleOutputs(modifierEventOutputs(event))
        if event.type == .flagsChanged { previousModifierFlags = event.flags }
    }

    private func modifierEventOutputs(_ event: KeyEventSnapshot) -> [HotkeyGestureController.Output] {
        let timestampMs = UInt64(event.timestamp / 1_000_000)
        if trigger.kind == .modifierChord {
            return modifierChordEventOutputs(event, timestampMs: timestampMs)
        }
        switch event.type {
        case .flagsChanged:
            return modifierFlagsChangedOutputs(
                flags: event.flags, timestampMs: timestampMs, changedKeyCode: UInt16(event.keyCode))
        case .keyDown:
            return modifierKeyDownOutputs(keyCode: event.keyCode, flags: event.flags, timestampMs: timestampMs)
        case .keyUp:
            return modifierKeyUpOutputs(keyCode: event.keyCode, timestampMs: timestampMs)
        default:
            return []
        }
    }

    private func modifierFlagsChangedOutputs(
        flags: CGEventFlags,
        timestampMs: UInt64,
        changedKeyCode: UInt16? = nil
    ) -> [HotkeyGestureController.Output] {
        guard let mask = targetMask else { return [] }
        let canHold = trigger != .fn && (gestureMode == .holdOnly || gestureMode == .doubleTapAndHold)
        let wasPressed = targetModifierWasPressed
        targetModifierWasPressed = ModifierKeyMatcher.tracksModifierPress(
            flags: flags, mask: mask, keyCode: trigger.modifierKeyCode,
            changedKeyCode: changedKeyCode, previouslyPressed: wasPressed
        )

        // Compare queued releases to the last delivered event. A timer may
        // already have seen several companions go up in the meantime.
        if targetModifierGestureIsActive, targetModifierWasPressed, let changedKeyCode,
            releasedCompanion(changedKeyCode, in: flags), flags.isSubset(of: previousModifierFlags),
            preheld.consumeQueuedRelease(flags, at: timestampMs)
        {
            return []
        }
        var newSides: CGEventFlags = []
        if canHold {
            newSides = preheld.observe(
                flags, changedKeyCode: changedKeyCode,
                timestampMs: timestampMs, heldPeers: ownsHeldTake ? peerInput : .none
            )
        }

        if preheld.awaitingReleaseEvent {
            // A companion key-up may have been queued just before the trigger
            // key-up. It cannot supply the timestamp or extend the deadline.
            guard let changedKeyCode, newSides.isEmpty,
                !recoveredTriggerIsContaminated(flags: flags)
            else { return interruptModifierGesture() }
            if targetModifierWasPressed,
                releasedCompanion(changedKeyCode, in: flags)
                    || (ownsHeldTake && peerInput.claimsModifierKeyCode(changedKeyCode))
            {
                return []
            }
            guard modifierReleasedInSnapshot(flags, mask: mask),
                modifierEventIdentifiesTrigger(flags: flags, changedKeyCode: changedKeyCode)
            else { return interruptModifierGesture() }
        }

        if targetModifierWasPressed != wasPressed {
            if targetModifierWasPressed {
                let companions = flags.intersection(ModifierKeyMatcher.trackedModifierMasks).subtracting(mask)
                var outputs: [HotkeyGestureController.Output] = []
                if trigger != .fn, !companions.isEmpty {
                    // A remapper can report a chord under a companion's key code.
                    // Only a fresh target press may inherit already-held modifiers.
                    guard canHold, activeRecordingMode == nil,
                        modifierEventIdentifiesTrigger(flags: flags, changedKeyCode: changedKeyCode),
                        !previousModifierFlags.contains(mask),
                        preheld.beginIfStable(companions, at: timestampMs)
                    else {
                        bareTap = false
                        return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
                    }
                    // Never let a modified press complete a pending double tap.
                    if gestureController.hasPendingTriggerPress {
                        outputs = gestureController.interrupted()
                    }
                }

                if let keyCode = trigger.modifierKeyCode,
                    ModifierKeyMatcher.oppositeSideModifierIsPressed(
                        flags: flags, keyCode: keyCode, changedKeyCode: changedKeyCode
                    )
                {
                    preheld.endPress()
                    return outputs
                }

                targetModifierGestureIsActive = true
                // Modifier down — start bare-tap tracking
                bareTap = true
                if trigger == .fn {
                    reconcilePassiveFnKeyState()
                    if passiveFnInputIsContaminated(flags: flags) {
                        logFnAdmissionRejected(flags: flags)
                        targetModifierGestureIsActive = false
                        bareTap = false
                        return interruptPendingPassiveFnWindow()
                    }
                }
                if gestureMode == .singleTapToggle {
                    return []
                }
                return outputs + gestureController.triggerPressed(timestampMs: timestampMs)
            }

            defer { preheld.endPress() }
            guard targetModifierGestureIsActive else {
                logReleaseIgnoredIfRecording()
                return []
            }
            targetModifierGestureIsActive = false
            let outputs: [HotkeyGestureController.Output]
            if bareTap {
                outputs =
                    gestureMode == .singleTapToggle
                    ? gestureController.triggerPressed(timestampMs: timestampMs)
                    : releaseModifier(timestampMs: timestampMs)
            } else {
                outputs = gestureMode == .singleTapToggle ? [] : gestureController.nonBareTriggerReleased()
            }
            bareTap = true
            return outputs
        }

        if let targetKeyCode = trigger.modifierKeyCode {
            // Prefer side-specific flag transitions, but include the changed
            // modifier keyCode as a fallback when macOS only reports the
            // generic modifier bit.
            let changedTrackedModifiers = unclaimedByPeers(
                Self.changedTrackedModifierKeyCodes(
                    from: previousModifierFlags,
                    to: flags,
                    changedKeyCode: changedKeyCode
                ).subtracting([targetKeyCode]).filter { code in
                    guard let mask = ModifierKeyMatcher.mask(for: HotkeyTrigger.modifierName(forKeyCode: code)),
                        preheld.inherited.contains(mask)
                    else { return true }
                    // A release of an inherited modifier is harmless. A new
                    // side or a re-press has already revoked the exemption.
                    return flags.contains(mask) && !preheld.allowed.contains(mask)
                }
            )
            // Synthesized events may provide only generic flags and an
            // unrelated key code, leaving changedTrackedModifiers empty.
            if targetModifierGestureIsActive,
                !changedTrackedModifiers.isEmpty || hasOtherModifiers(in: flags, excluding: mask)
            {
                bareTap = false
                return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
            }
            // The target gesture is inactive while double-tap mode waits for a
            // second tap. Opposite-side modifier taps still need to cancel
            // that pending tap.
            if let oppositeKeyCode = HotkeyTrigger.oppositeModifierKeyCode(for: targetKeyCode),
               changedTrackedModifiers.contains(oppositeKeyCode),
               ModifierKeyMatcher.sideSpecificModifierIsPressed(
                   flags: flags,
                   keyCode: oppositeKeyCode,
                   changedKeyCode: changedKeyCode,
                   previouslyPressed: false
               ) {
                return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
            }
            return []
        }

        // Additional modifier changes invalidate the "bare modifier" assumption
        // just like a regular keyDown would. For passive built-in Fn, key off the
        // physical transition rather than current flags so both press and release
        // cancel an active gesture or an outstanding second-tap window.
        if trigger == .fn {
            let changedModifiers = unclaimedByPeers(
                Self.changedTrackedModifierKeyCodes(
                    from: previousModifierFlags,
                    to: flags,
                    changedKeyCode: changedKeyCode
                ).subtracting([HotkeyTrigger.canonicalFnKeyCode])
            )
            let capsLockChanged =
                changedKeyCode == 57
                && previousModifierFlags.contains(.maskAlphaShift) != flags.contains(.maskAlphaShift)
            guard !changedModifiers.isEmpty || capsLockChanged else { return [] }

            if targetModifierGestureIsActive {
                bareTap = false
                return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
            }
            return interruptPendingPassiveFnWindow()
        }

        // A generic binding still has only one trigger during a modified hold.
        // Adding its other side does not change the generic mask.
        let addedTargetSide = preheld.pressStartedMs != nil && newSides.contains(mask)
        guard targetModifierGestureIsActive, addedTargetSide || hasOtherModifiers(in: flags, excluding: mask) else {
            return []
        }

        bareTap = false
        return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
    }

    private func modifierReleasedInSnapshot(_ flags: CGEventFlags, mask: CGEventFlags) -> Bool {
        if !flags.contains(mask) { return true }
        // A held peer can keep the family flag set after the owner's key-up.
        // Missing side bits alone are not positive evidence of release.
        guard ownsHeldTake, let code = trigger.modifierKeyCode,
            let opposite = HotkeyTrigger.oppositeModifierKeyCode(for: code),
            peerInput.claimsModifierKeyCode(opposite)
        else { return false }
        return ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: opposite)
            && !ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: code)
    }

    private func modifierEventIdentifiesTrigger(flags: CGEventFlags, changedKeyCode: UInt16?) -> Bool {
        if let changedKeyCode { return trigger.matchesModifierKeyCode(changedKeyCode) }
        guard let keyCode = trigger.modifierKeyCode else { return true }
        return ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: keyCode)
    }

    private func releasedCompanion(_ code: UInt16, in flags: CGEventFlags) -> Bool {
        guard let mask = ModifierKeyMatcher.mask(for: HotkeyTrigger.modifierName(forKeyCode: code)),
            preheld.inherited.contains(mask), previousModifierFlags.contains(mask)
        else { return false }
        if !flags.contains(mask) { return true }
        return ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: previousModifierFlags, keyCode: code)
            && !ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: code)
    }

    private func releaseModifier(timestampMs: UInt64) -> [HotkeyGestureController.Output] {
        if trigger == .fn { return gestureController.triggerReleased(timestampMs: timestampMs) }
        return gestureController.modifierReleased(timestampMs: timestampMs, modifiedSince: preheld.pressStartedMs)
    }

    private func modifierKeyDownOutputs(
        keyCode: Int64,
        flags: CGEventFlags,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        let physicalKeyCode = UInt16(keyCode)
        let isPeerKey = claimPeerKeyDown(physicalKeyCode, flags: flags.rawValue)
        if trigger == .fn, Self.isTrackableNonFnKeyCode(physicalKeyCode) {
            releaseObservedKeyCodes.remove(physicalKeyCode)
            guard pressedNonFnKeyCodes.insert(physicalKeyCode).inserted else {
                return []
            }
            if targetModifierGestureIsActive, !isPeerKey {
                bareTap = false
            }
        }

        if keyCode == 53 { // Escape
            return escapeOutputs()
        } else if !HotkeyTrigger.isFnKeyCode(physicalKeyCode) {
            // Skip Fn/Globe key (63/179) — macOS generates a synthetic keyDown
            // with keyCode 179 when Fn is released (for "Change Input Source" or
            // "Show Emoji & Symbols"). Without this guard, that keyDown resets the
            // gesture state machine during modifier-only gestures.
            //
            // A peer shortcut's key is not typing, so it leaves the bare tap alone.
            if isPeerKey { return [] }
            if preheld.awaitingReleaseEvent { return interruptModifierGesture() }
            // Non-Escape key pressed — invalidate bare-tap if modifier is held
            if targetModifierGestureIsActive {
                bareTap = false
            }

            // Gesture interruption: a regular key press means the user is typing,
            // not performing a bare hotkey gesture.
            if gestureMode == .singleTapToggle {
                return []
            }
            return gestureController.interrupted()
        }
        return []
    }

    private func modifierKeyUpOutputs(
        keyCode: Int64,
        timestampMs _: UInt64
    ) -> [HotkeyGestureController.Output] {
        let physicalKeyCode = UInt16(keyCode)
        let wasPeerKey = releasePeerKey(physicalKeyCode)
        guard trigger == .fn,
            Self.isTrackableNonFnKeyCode(physicalKeyCode)
        else {
            return []
        }
        pressedNonFnKeyCodes.remove(physicalKeyCode)
        releaseObservedKeyCodes.insert(physicalKeyCode)
        if wasPeerKey { return [] }
        guard targetModifierGestureIsActive else {
            return interruptPendingPassiveFnWindow()
        }

        bareTap = false
        return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
    }

    // Test seam: lets unit tests exercise the real modifier-path state logic
    // without constructing CGEvents or arming timers.
    func modifierFlagsChangedOutputsForTesting(
        flags: CGEventFlags,
        timestampMs: UInt64,
        changedKeyCode: UInt16? = nil
    ) -> [HotkeyGestureController.Output] {
        let outputs = modifierFlagsChangedOutputs(
            flags: flags,
            timestampMs: timestampMs,
            changedKeyCode: changedKeyCode
        )
        rememberRecordingState(for: outputs)
        previousModifierFlags = flags
        return outputs
    }

    func modifierKeyDownOutputsForTesting(
        keyCode: Int64,
        timestampMs: UInt64,
        flags: CGEventFlags = []
    ) -> [HotkeyGestureController.Output] {
        let outputs = modifierKeyDownOutputs(keyCode: keyCode, flags: flags, timestampMs: timestampMs)
        rememberRecordingState(for: outputs)
        return outputs
    }

    func modifierKeyUpOutputsForTesting(
        keyCode: Int64,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        let outputs = modifierKeyUpOutputs(keyCode: keyCode, timestampMs: timestampMs)
        rememberRecordingState(for: outputs)
        return outputs
    }

    /// Enqueue on the real relay without yielding main to its delivery block.
    private func enqueueForTesting(_ event: HotkeyTapEvent) {
        let relay = tapRelay ?? HotkeyTapRelay(manager: self, generation: tapGeneration, trigger: trigger)
        tapRelay = relay
        relay.forward(event)
    }

    func queueKeyDownForTesting(code: UInt16, flags: CGEventFlags, timestampMs: UInt64) {
        let event = KeyEventSnapshot(
            type: .keyDown, keyCode: Int64(code), flags: flags, timestamp: timestampMs * 1_000_000)
        enqueueForTesting(.key(event))
    }

    func queueTapInterruptionForTesting() {
        enqueueForTesting(.tapReenabled)
    }

    func queueModifierChangeForTesting(flags: CGEventFlags, code: UInt16, timestampMs: UInt64) {
        let event = KeyEventSnapshot(
            type: .flagsChanged, keyCode: Int64(code), flags: flags, timestamp: timestampMs * 1_000_000)
        enqueueForTesting(.key(event))
    }

    /// Runs one physical event through the same path as a live tap, callbacks
    /// included. Timers armed by the event are left to the caller's seams.
    func processForTesting(type: CGEventType, keyCode: UInt16, flags: CGEventFlags, timestampMs: UInt64) {
        process(
            KeyEventSnapshot(
                type: type,
                keyCode: Int64(keyCode),
                flags: flags,
                timestamp: timestampMs * 1_000_000
            )
        )
    }

    func setPhysicalKeyStateProviderForTesting(
        _ provider: @escaping (UInt16) -> Bool
    ) {
        sessionKeyStateProvider = provider
        passiveFnKeyStateProvider = provider
        reconcilePassiveFnKeyState()
    }

    func setKeyStateProvidersForTesting(
        session: @escaping (UInt16) -> Bool,
        hid: @escaping (UInt16) -> Bool
    ) {
        sessionKeyStateProvider = session
        passiveFnKeyStateProvider = hid
        reconcilePassiveFnKeyState()
    }

    /// Exercises the same marked-event boundary and filter as the live relay.
    @discardableResult
    func processEventForTesting(type: CGEventType, event: CGEvent) -> Bool {
        guard let snapshot = KeyEventSnapshot(type: type, event: event) else { return false }
        let swallow = testingTapFilter.shouldSwallow(
            type: type, keyCode: UInt16(snapshot.keyCode), flags: snapshot.flags.rawValue)
        process(snapshot)
        return swallow
    }

    func setPhysicalFlagsProviderForTesting(_ provider: @escaping () -> CGEventFlags) {
        physicalFlagsProvider = provider
    }

    func startupDebounceElapsedForTesting(flags: CGEventFlags? = nil) -> [HotkeyGestureController.Output] {
        let outputs = timerElapsed(.startup, flags: flags ?? previousModifierFlags)
        rememberRecordingState(for: outputs)
        return outputs
    }

    func holdWindowElapsedForTesting(
        flags: CGEventFlags? = nil, continuousDelivery: Bool? = nil
    ) -> [HotkeyGestureController.Output] {
        let outputs = timerElapsed(.hold, flags: flags ?? previousModifierFlags, continuousDelivery: continuousDelivery)
        rememberRecordingState(for: outputs)
        return outputs
    }

    var scheduledHoldTimerForTesting: DispatchWorkItem? { holdTimer }

    func syncModifierPressedStateForTesting(flags: CGEventFlags) {
        syncModifierPressedState(flags: flags)
    }

    @discardableResult
    func recoverFromDisabledTapForTesting(
        flags: CGEventFlags? = nil,
        triggerKeyPressed: Bool = false,
        timestampMs: UInt64 = HotkeyManager.currentTimestampMs()
    ) -> [HotkeyGestureController.Output] {
        testingTapFilter.tapReenabled(triggerKeyPressed: triggerKeyPressed)
        return recoverFromDisabledTap(
            flags: flags,
            triggerKeyPressed: triggerKeyPressed,
            timestampMs: timestampMs
        )
    }

    func chordTriggerKeyUpOutputsForTesting(
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        let outputs = chordTriggerKeyUpOutputs(timestampMs: timestampMs)
        rememberRecordingState(for: outputs)
        return outputs
    }

    /// Runs the tap-thread consume decision and the main-thread gesture step
    /// for one event, as a live tap would.
    func chordEventDecisionForTesting(
        type: CGEventType,
        keyCode: UInt16,
        flags: UInt64,
        timestampMs: UInt64
    ) -> (outputs: [HotkeyGestureController.Output], shouldSwallow: Bool) {
        let shouldSwallow = testingTapFilter.shouldSwallow(type: type, keyCode: keyCode, flags: flags)
        let outputs = chordEventOutputs(
            type: type,
            keyCode: keyCode,
            flags: flags & Self.relevantModifierBits,
            timestampMs: timestampMs
        )
        rememberRecordingState(for: outputs)
        return (outputs, shouldSwallow)
    }

    func keyCodeEventDecisionForTesting(
        type: CGEventType,
        keyCode: UInt16,
        timestampMs: UInt64,
        flags: UInt64 = 0
    ) -> (outputs: [HotkeyGestureController.Output], shouldSwallow: Bool) {
        guard let triggerCode = trigger.keyCode else {
            return ([], false)
        }
        let shouldSwallow = testingTapFilter.shouldSwallow(type: type, keyCode: keyCode, flags: flags)
        let outputs = keyCodeEventOutputs(
            type: type,
            keyCode: keyCode,
            flags: flags,
            triggerCode: triggerCode,
            timestampMs: timestampMs
        )
        rememberRecordingState(for: outputs)
        return (outputs, shouldSwallow)
    }

    func modifierChordFlagsChangedOutputsForTesting(
        flags: CGEventFlags,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        let outputs = modifierChordFlagsChangedOutputs(flags: flags, timestampMs: timestampMs)
        rememberRecordingState(for: outputs)
        return outputs
    }

    func modifierChordKeyDownOutputsForTesting(
        keyCode: Int64,
        timestampMs: UInt64,
        flags: CGEventFlags = []
    ) -> [HotkeyGestureController.Output] {
        let outputs = modifierChordKeyDownOutputs(keyCode: keyCode, flags: flags, timestampMs: timestampMs)
        rememberRecordingState(for: outputs)
        return outputs
    }

    // MARK: - KeyCode Trigger Path

    private func handleKeyCodeEvent(_ event: KeyEventSnapshot) {
        guard let triggerCode = trigger.keyCode else { return }

        handleOutputs(
            keyCodeEventOutputs(
                type: event.type,
                keyCode: UInt16(event.keyCode),
                flags: event.flags.rawValue,
                triggerCode: triggerCode,
                timestampMs: UInt64(event.timestamp / 1_000_000)
            )
        )
    }

    private func keyCodeEventOutputs(
        type: CGEventType,
        keyCode: UInt16,
        flags: UInt64,
        triggerCode: UInt16,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        if type == .keyDown {
            if keyCode == triggerCode {
                // Edge detection: ignore key-repeat (macOS sends repeated keyDown for held keys)
                guard !triggerKeyIsPressed else { return [] }
                triggerKeyIsPressed = true

                return gestureController.triggerPressed(timestampMs: timestampMs)
            } else if keyCode == 53 { // Escape
                return escapeOutputs()
            } else if claimPeerKeyDown(keyCode, flags: flags) {
                return []
            } else {
                // Gesture interruption: a regular key press means the user is typing,
                // not performing a bare hotkey gesture.
                return gestureController.interrupted()
            }
        } else if type == .keyUp {
            if keyCode == triggerCode {
                guard triggerKeyIsPressed else { return [] }
                triggerKeyIsPressed = false
                return gestureController.triggerReleased(timestampMs: timestampMs)
            }
            releasePeerKey(keyCode)
        }
        // flagsChanged events are ignored for keyCode triggers

        return []
    }

    // MARK: - Chord Trigger Path

    private func handleChordEvent(_ event: KeyEventSnapshot) {
        handleOutputs(
            chordEventOutputs(
                type: event.type,
                keyCode: UInt16(event.keyCode),
                flags: event.flags.rawValue & Self.relevantModifierBits,
                timestampMs: UInt64(event.timestamp / 1_000_000)
            )
        )
    }

    private func chordEventOutputs(
        type: CGEventType,
        keyCode: UInt16,
        flags: UInt64,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        guard let triggerCode = trigger.keyCode else { return [] }

        if type == .keyDown {
            if keyCode == triggerCode {
                // An accepted press keeps its hold through auto-repeat, including
                // when an extra modifier arrives. Losing a required modifier is
                // release-any-part, and flagsChanged usually reports it first.
                if triggerKeyIsPressed {
                    if flags & requiredChordFlags == requiredChordFlags || chordModifierReleased {
                        return []
                    }
                    chordModifierReleased = true
                    return gestureController.interrupted()
                }
                // A rejected press stays rejected until key-up, so a later
                // repeat whose modifiers have become exact does not start.
                guard !chordKeyDownSettled else { return [] }

                guard trigger.chordEventMatches(flags: flags) else {
                    chordKeyDownSettled = true
                    return gestureController.interrupted()
                }

                triggerKeyIsPressed = true
                chordKeyDownSettled = true
                chordModifierReleased = false

                return gestureController.triggerPressed(timestampMs: timestampMs)
            } else if keyCode == 53 { // Escape
                return escapeOutputs()
            } else if claimPeerKeyDown(keyCode, flags: flags) {
                return []
            } else {
                // Gesture interruption
                return gestureController.interrupted()
            }
        } else if type == .keyUp {
            if keyCode == triggerCode {
                chordKeyDownSettled = false
                guard triggerKeyIsPressed else { return [] }
                return chordTriggerKeyUpOutputs(timestampMs: timestampMs)
            }
            releasePeerKey(keyCode)
        } else if type == .flagsChanged {
            // Release-any-part: if a required modifier is released while trigger key is held,
            // end dictation and mark that we already sent fnUp.
            if triggerKeyIsPressed && !chordModifierReleased {
                if flags & requiredChordFlags != requiredChordFlags {
                    chordModifierReleased = true
                    return gestureController.triggerReleased(timestampMs: timestampMs)
                }
            }
        }

        return []
    }

    // MARK: - Modifier-Only Chord Trigger Path

    private func modifierChordEventOutputs(
        _ event: KeyEventSnapshot, timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        switch event.type {
        case .flagsChanged:
            return modifierChordFlagsChangedOutputs(
                flags: event.flags, timestampMs: timestampMs, changedKeyCode: UInt16(event.keyCode))
        case .keyDown:
            return modifierChordKeyDownOutputs(keyCode: event.keyCode, flags: event.flags, timestampMs: timestampMs)
        case .keyUp:
            releasePeerKey(UInt16(event.keyCode))
        default: break
        }
        return []
    }

    private func modifierChordFlagsChangedOutputs(
        flags: CGEventFlags,
        timestampMs: UInt64,
        changedKeyCode: UInt16? = nil
    ) -> [HotkeyGestureController.Output] {
        previousModifierFlags = flags
        let requiredPressed = ModifierKeyMatcher.modifierChordRequiredComponentsArePressed(
            trigger: trigger,
            flags: flags
        )
        let exactPressed = modifierChordIsExact(in: flags)
        let wasRequiredPressed = modifierChordRequiredWasPressed
        modifierChordRequiredWasPressed = requiredPressed

        if preheld.awaitingReleaseEvent, requiredPressed {
            if exactPressed, let changedKeyCode, peerInput.claimsModifierKeyCode(changedKeyCode) { return [] }
            return interruptModifierGesture()
        }

        guard requiredPressed else {
            modifierChordBlockedUntilRelease = false
            guard modifierChordGestureIsActive else {
                bareTap = true
                return []
            }
            if ownsHeldTake, gestureController.hasPendingTriggerPress,
                !cleanChordRelease(in: flags, changedKeyCode: changedKeyCode)
            {
                return interruptModifierGesture()
            }
            preheld.awaitingReleaseEvent = false
            modifierChordGestureIsActive = false

            let outputs: [HotkeyGestureController.Output]
            if bareTap {
                outputs =
                    gestureMode == .singleTapToggle
                    ? gestureController.triggerPressed(timestampMs: timestampMs)
                    : gestureController.modifierReleased(timestampMs: timestampMs, modifiedSince: nil)
            } else {
                outputs = gestureMode == .singleTapToggle ? [] : gestureController.nonBareTriggerReleased()
            }
            bareTap = true
            return outputs
        }

        if !wasRequiredPressed {
            bareTap = true
            modifierChordBlockedUntilRelease = !exactPressed
        }

        if modifierChordGestureIsActive, !exactPressed {
            modifierChordBlockedUntilRelease = true
            guard bareTap else { return [] }
            bareTap = false
            return gestureMode == .singleTapToggle ? [] : gestureController.interrupted()
        }

        if exactPressed, !modifierChordGestureIsActive {
            guard !modifierChordBlockedUntilRelease else { return [] }
            modifierChordGestureIsActive = true
            bareTap = true
            if gestureMode == .singleTapToggle {
                return []
            }
            return gestureController.triggerPressed(timestampMs: timestampMs)
        }

        return []
    }

    private func modifierChordKeyDownOutputs(
        keyCode: Int64,
        flags: CGEventFlags,
        timestampMs _: UInt64
    ) -> [HotkeyGestureController.Output] {
        if keyCode == 53 {
            return escapeOutputs()
        } else if !HotkeyTrigger.isFnKeyCode(UInt16(keyCode)) {
            if claimPeerKeyDown(UInt16(keyCode), flags: flags.rawValue) { return [] }
            if preheld.awaitingReleaseEvent { return interruptModifierGesture() }
            if modifierChordGestureIsActive {
                bareTap = false
            }
            if gestureMode == .singleTapToggle {
                return []
            }
            return gestureController.interrupted()
        }
        return []
    }

    // MARK: - Peer Shortcuts

    /// A held take, provisional capture included, is the only state a peer
    /// shortcut's input could break. Idle and pending gestures keep being
    /// interrupted by any other input.
    private var ownsHeldTake: Bool { activeRecordingMode == .holdToTalk }

    var hasProvisionalHoldRequiringContinuity: Bool {
        ownsHeldTake && gestureController.hasPendingTriggerPress
            && (preheld.pressStartedMs != nil || preheld.awaitingReleaseEvent)
    }

    enum RefreshDecision {
        case resume(PreheldModifiers?)
        case discard
        case cancel
        case stop
        case finishPendingStop
    }

    func stopForRefresh() -> RefreshDecision {
        // Stop waits for in-flight callbacks. Inspect their queued input
        // before stop() invalidates the relay and clears the gesture.
        backgroundTap?.stop()
        backgroundTap = nil
        defer { stop() }
        if let stopTailTimer {
            // Complete the already requested stop without signalling a cancelled tail.
            stopTailTimer.cancel()
            self.stopTailTimer = nil
            return .finishPendingStop
        }
        guard ownsHeldTake else { return .resume(nil) }

        // Run the same gesture decisions as live delivery, without dispatching
        // callbacks to a retiring listener. Later input belongs to another press.
        for pending in tapRelay?.pendingModifierEvents ?? [] {
            switch pending {
            case .tapReenabled:
                if hasProvisionalHoldRequiringContinuity { return .discard }
            case .key(let event):
                guard let code = UInt16(exactly: event.keyCode) else { continue }
                if event.type == .flagsChanged, let mask = targetMask,
                    !trigger.matchesModifierKeyCode(code),
                    !ModifierKeyMatcher.tracksModifierPress(
                        flags: event.flags, mask: mask, keyCode: trigger.modifierKeyCode,
                        changedKeyCode: code, previouslyPressed: true)
                {
                    // An unrelated event cannot qualify a pending hold. After
                    // confirmation, still process it to catch a short release.
                    if gestureController.hasPendingTriggerPress { return .discard }
                }
                let outputs = modifierEventOutputs(event)
                if event.type == .flagsChanged { previousModifierFlags = event.flags }
                for output in outputs {
                    switch output {
                    case .discardRecording: return .discard
                    case .cancelRecording: return .cancel
                    case .stopRecording: return .stop
                    default: break
                    }
                }
            }
        }
        if hasProvisionalHoldRequiringContinuity { return .discard }
        return .resume(preheld.pressStartedMs == nil ? nil : preheld)
    }

    func finishQueuedHoldRelease() {
        resetToIdle()
        handleStopRecordingOutput(recordingModeBeforeOutputs: .holdToTalk)
    }

    func resumeConfirmedHold(with modifiers: PreheldModifiers) {
        preheld = modifiers
        resumeRecording(mode: .holdToTalk)
    }

    /// Tracked modifier bits in `flags` held only for peer shortcuts.
    private func peerModifierFlags(in flags: CGEventFlags, excluding own: CGEventFlags) -> CGEventFlags {
        ownsHeldTake ? peerInput.claimedModifierFlags(in: flags, excluding: own) : []
    }

    private func hasOtherModifiers(in flags: CGEventFlags, excluding mask: CGEventFlags) -> Bool {
        let peers = peerModifierFlags(in: flags, excluding: mask)
        return ModifierKeyMatcher.hasOtherModifiers(in: flags, excluding: mask.union(peers).union(preheld.allowed))
    }

    /// Drops the modifier keys that belong to peer shortcuts.
    private func unclaimedByPeers(_ keyCodes: Set<UInt16>) -> Set<UInt16> {
        ownsHeldTake ? keyCodes.filter { !peerInput.claimsModifierKeyCode($0) } : keyCodes
    }

    /// Modifiers held for a peer shortcut do not make the modifier chord inexact.
    private func modifierChordIsExact(in flags: CGEventFlags) -> Bool {
        let peerHeld = peerModifierFlags(
            in: flags, excluding: CGEventFlags(rawValue: trigger.modifierChordEventFlags))
        return ModifierKeyMatcher.modifierChordMatches(trigger: trigger, flags: flags.subtracting(peerHeld))
    }

    /// The chord is incomplete. Only missing components are allowed, and a
    /// delivered release must name one of those components.
    private func cleanChordRelease(in flags: CGEventFlags, changedKeyCode: UInt16? = nil) -> Bool {
        let required = CGEventFlags(rawValue: trigger.modifierChordEventFlags)
        guard !hasOtherModifiers(in: flags, excluding: required) else { return false }
        let sides = trigger.modifierChordKeyCodes
        for code in sides {
            if let opposite = HotkeyTrigger.oppositeModifierKeyCode(for: code),
                !sides.contains(opposite),
                ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: opposite)
            {
                return false
            }
        }
        guard let changedKeyCode else { return true }
        return trigger.normalizedModifierChordComponents.contains { component in
            if let code = component.keyCode {
                return code == changedKeyCode
                    && !ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: code)
            }
            guard let mask = ModifierKeyMatcher.mask(for: component.modifierName) else { return false }
            return HotkeyTrigger.modifierName(forKeyCode: changedKeyCode) == component.modifierName
                && !flags.contains(mask)
        }
    }

    /// True when a keyDown belongs to a peer shortcut and must not interrupt
    /// the held take. The key stays claimed until its keyUp, whatever its chord
    /// modifiers do meanwhile. Escape is never peer input.
    private func claimPeerKeyDown(_ keyCode: UInt16, flags: UInt64) -> Bool {
        guard ownsHeldTake, keyCode != 53,
            claimedPeerKeyCodes.contains(keyCode) || peerInput.claimsKey(keyCode, flags: flags)
        else { return false }
        claimedPeerKeyCodes.insert(keyCode)
        return true
    }

    @discardableResult
    private func releasePeerKey(_ keyCode: UInt16) -> Bool {
        claimedPeerKeyCodes.remove(keyCode) != nil
    }

    private func escapeOutputs() -> [HotkeyGestureController.Output] {
        // A pending hold or second-tap window has not started a take, so Escape
        // still clears it. A live take keeps `activeRecordingMode` set, so
        // Escape stays ignored when the setting is off.
        if shouldCancelOnEscape() || activeRecordingMode == nil {
            // Every manager sees the same physical Escape. Only the dispatcher
            // may cancel the take or move through the cancel window.
            return shouldDispatchEscape()
                ? gestureController.escapePressed()
                : gestureController.escapePressedWithoutOwnership()
        }
        return []
    }

    /// Notify state machine that cancel was triggered via UI (not Esc).
    /// Blocks hotkey during the cancel countdown window.
    public func notifyCancelledByUI() {
        cancelStopTailTimer()
        gestureController.notifyCancelledByUI()
        activeRecordingMode = nil
    }

    public func suppressUntilReset() {
        cancelStartupTimer()
        cancelHoldTimer()
        cancelStopTailTimer()
        gestureController.suppressUntilReset()
        activeRecordingMode = nil
    }

    /// Resume recording mode after undo, so hotkey stops the recording correctly.
    public func resumeRecording(mode: FnKeyStateMachine.RecordingMode) {
        gestureController.resumeRecording(mode: mode)
        activeRecordingMode = mode
    }

    public func syncRecordingMode(_ mode: FnKeyStateMachine.RecordingMode) {
        // Startup can finish during a hold-to-talk stop tail. That take is
        // ending; resuming it would ignore a re-press until the tail stops
        // capture under the held trigger.
        guard stopTailTimer == nil else { return }
        // A mode sync cannot confirm a modified press or resolve a release in flight.
        if mode == .holdToTalk, hasProvisionalHoldRequiringContinuity {
            return
        }
        if let resumeMode = Self.resumeMode(mode, for: gestureMode) {
            resumeRecording(mode: resumeMode)
        } else {
            suppressUntilReset()
        }
    }

    /// Reset state machine to idle (e.g., after cancel countdown expires).
    public func resetToIdle(flags: CGEventFlags? = nil) {
        resetGestureState(flags: flags, triggerKeyPressed: false)
    }

    static func resumeMode(
        _ activeMode: FnKeyStateMachine.RecordingMode?,
        for gestureMode: HotkeyGestureController.Mode
    ) -> FnKeyStateMachine.RecordingMode? {
        guard let activeMode else { return nil }
        switch (activeMode, gestureMode) {
        case (.persistent, .singleTapToggle),
             (.persistent, .doubleTapOnly),
             (.persistent, .doubleTapAndHold),
             (.holdToTalk, .holdOnly),
             (.holdToTalk, .doubleTapAndHold):
            return activeMode
        case (.persistent, .holdOnly),
             (.holdToTalk, .singleTapToggle),
             (.holdToTalk, .doubleTapOnly):
            return nil
        }
    }

    static func shouldSuppressPeer(
        _ activeMode: FnKeyStateMachine.RecordingMode?,
        for gestureMode: HotkeyGestureController.Mode
    ) -> Bool {
        guard activeMode != nil else { return false }
        return resumeMode(activeMode, for: gestureMode) == nil
    }

    @discardableResult
    private func recoverFromDisabledTap(
        flags: CGEventFlags? = nil,
        timestampMs: UInt64 = HotkeyManager.currentTimestampMs()
    ) -> [HotkeyGestureController.Output] {
        recoverFromDisabledTap(
            flags: flags,
            triggerKeyPressed: currentPhysicalTriggerKeyIsPressed(),
            timestampMs: timestampMs
        )
    }

    @discardableResult
    private func recoverFromDisabledTap(
        flags suppliedFlags: CGEventFlags? = nil,
        triggerKeyPressed: Bool,
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        // The tap may have missed events, so trust the key-state snapshot again.
        releaseObservedKeyCodes.removeAll(keepingCapacity: true)
        // A peer key released while the tap was down no longer excuses typing it.
        claimedPeerKeyCodes = claimedPeerKeyCodes.filter(sessionKeyStateProvider)
        // Use the same snapshot for the trigger and any accompanying modifiers.
        let flags = suppliedFlags ?? physicalFlagsProvider()
        let triggerPressed = currentPhysicalTriggerIsPressed(
            flags: flags,
            triggerKeyPressed: triggerKeyPressed
        )

        if trigger == .fn {
            let capsLockChangedWhileTapWasDisabled =
                previousModifierFlags.contains(.maskAlphaShift)
                != flags.contains(.maskAlphaShift)
            let capsLockContaminatesCurrentGesture =
                capsLockChangedWhileTapWasDisabled
                && (targetModifierGestureIsActive || gestureController.hasPendingTriggerPress)
            reconcilePassiveFnKeyState()
            // A peer key pressed while the tap was down is still peer input.
            if ownsHeldTake {
                claimedPeerKeyCodes.formUnion(
                    pressedNonFnKeyCodes.filter { peerInput.claimsKey($0, flags: flags.rawValue) }
                )
            }
            if triggerPressed,
                passiveFnInputIsContaminated(flags: flags)
                    || capsLockContaminatesCurrentGesture
            {
                cancelStartupTimer()
                cancelHoldTimer()
                syncRecoveredTriggerState(
                    flags: flags,
                    triggerKeyPressed: triggerKeyPressed,
                    triggerPressed: triggerPressed
                )
                let outputs = gestureController.interrupted()
                targetModifierGestureIsActive = false
                bareTap = false
                handleOutputs(outputs)
                return outputs
            }
        }

        // Preserve clean pending starts during warm-mic restart. A shared
        // modified press needs continuous observation to qualify as a hold.
        if activeRecordingMode == nil {
            guard triggerPressed, gestureController.hasPendingTriggerPress else {
                resetGestureState(flags: flags, triggerKeyPressed: triggerKeyPressed)
                return []
            }
        } else {
            cancelStartupTimer()
            // Keep the original deadline for a clean, still-pending hold.
            // Interrupted gestures cancel it through their outputs below.
            if !triggerPressed || !gestureController.hasPendingTriggerPress {
                cancelHoldTimer()
            }
        }

        let isModifierGesture = trigger.kind == .modifier || trigger.kind == .modifierChord
        let wasInterrupted = isModifierGesture && !bareTap
        syncRecoveredTriggerState(
            flags: flags,
            triggerKeyPressed: triggerKeyPressed,
            triggerPressed: triggerPressed
        )
        guard activeRecordingMode != .persistent else { return [] }

        let outputs: [HotkeyGestureController.Output]
        if triggerPressed {
            // A release and re-press during downtime looks exactly like a
            // continuous hold. Never carry the old deadline across that gap.
            let lostContinuity =
                preheld.awaitingReleaseEvent
                || (gestureMode == .doubleTapAndHold && preheld.pressStartedMs != nil
                    && gestureController.hasPendingTriggerPress)
            guard isModifierGesture, !bareTap || lostContinuity else { return [] }
            outputs = interruptModifierGesture()
        } else {
            // Recovery time cannot qualify a missed release as a completed hold.
            let invalidHold =
                preheld.awaitingReleaseEvent
                || (preheld.pressStartedMs != nil
                    && (gestureController.hasPendingTriggerPress || recoveredTriggerIsContaminated(flags: flags)))
            outputs =
                wasInterrupted || invalidHold
                ? gestureController.nonBareTriggerReleased()
                : gestureController.triggerReleased(timestampMs: timestampMs)
            preheld.endPress()
        }
        handleOutputs(outputs)
        return outputs
    }

    private func interruptModifierGesture() -> [HotkeyGestureController.Output] {
        targetModifierGestureIsActive = false
        modifierChordGestureIsActive = false
        modifierChordBlockedUntilRelease = modifierChordRequiredWasPressed
        bareTap = false
        preheld.endPress()
        return gestureController.interrupted()
    }

    private func resetGestureState(flags: CGEventFlags? = nil, triggerKeyPressed: Bool) {
        cancelStartupTimer()
        cancelHoldTimer()
        triggerKeyIsPressed = triggerKeyPressed
        chordKeyDownSettled = triggerKeyPressed
        chordModifierReleased = false
        targetModifierGestureIsActive = false
        modifierChordGestureIsActive = false
        modifierChordRequiredWasPressed = false
        modifierChordBlockedUntilRelease = false
        activeRecordingMode = nil
        preheld.endPress()
        bareTap = true
        gestureController.reset()
        reconcilePassiveFnKeyState()
        syncModifierPressedState(flags: flags)
        syncModifierChordPressedState(flags: flags)
    }

    private static func currentTimestampMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    private func currentPhysicalTriggerIsPressed(
        flags currentFlags: CGEventFlags,
        triggerKeyPressed: Bool
    ) -> Bool {
        switch trigger.kind {
        case .modifier:
            if let targetKeyCode = trigger.modifierKeyCode {
                guard let mask = targetMask, currentFlags.contains(mask) else { return false }
                if ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: currentFlags, keyCode: targetKeyCode) {
                    return true
                }
                // Some remappers omit both side bits. Use the same independent
                // key evidence for a timer and a replacement listener.
                return !ModifierKeyMatcher.oppositeSideModifierIsPressed(flags: currentFlags, keyCode: targetKeyCode)
                    && sessionKeyStateProvider(targetKeyCode)
            }
            return ModifierKeyMatcher.modifierIsPressed(trigger: trigger, flags: currentFlags)
        case .keyCode:
            return triggerKeyPressed
        case .chord:
            guard triggerKeyPressed else { return false }
            return currentFlags.rawValue & requiredChordFlags == requiredChordFlags
        case .modifierChord:
            return ModifierKeyMatcher.modifierChordRequiredComponentsArePressed(
                trigger: trigger,
                flags: currentFlags
            )
        case .disabled:
            return false
        }
    }

    private func syncRecoveredTriggerState(
        flags: CGEventFlags,
        triggerKeyPressed: Bool,
        triggerPressed: Bool
    ) {
        triggerKeyIsPressed = triggerKeyPressed
        chordKeyDownSettled = triggerKeyPressed
        let newSides = syncModifierPressedState(flags: flags, triggerPressed: triggerPressed)
        syncModifierChordPressedState(flags: flags)

        switch trigger.kind {
        case .modifier:
            targetModifierGestureIsActive = triggerPressed
            if triggerPressed, recoveredTriggerIsContaminated(flags: flags, newSides: newSides) {
                bareTap = false
            }
            if !triggerPressed {
                bareTap = true
            }
        case .chord:
            if triggerPressed {
                chordModifierReleased = false
            } else if triggerKeyPressed {
                chordModifierReleased = true
            }
        case .modifierChord:
            modifierChordGestureIsActive = triggerPressed
            modifierChordBlockedUntilRelease = !triggerPressed && modifierChordRequiredWasPressed
            if triggerPressed, recoveredTriggerIsContaminated(flags: flags) {
                bareTap = false
            }
            if !triggerPressed {
                bareTap = true
            }
        default:
            break
        }
    }

    private func recoveredTriggerIsContaminated(flags currentFlags: CGEventFlags, newSides: CGEventFlags = []) -> Bool {
        switch trigger.kind {
        case .modifier:
            guard let mask = targetMask else { return false }
            if hasOtherModifiers(in: currentFlags, excluding: mask) { return true }
            if trigger == .fn {
                if !pressedNonFnKeyCodes.subtracting(claimedPeerKeyCodes).isEmpty {
                    return true
                }
            }
            if let targetKeyCode = trigger.modifierKeyCode {
                // The opposite side held for a peer shortcut is not contamination.
                guard let oppositeKeyCode = HotkeyTrigger.oppositeModifierKeyCode(for: targetKeyCode),
                    !unclaimedByPeers([oppositeKeyCode]).isEmpty
                else { return false }
                return ModifierKeyMatcher.sideSpecificModifierIsPressed(
                    flags: currentFlags,
                    keyCode: oppositeKeyCode
                )
            }
            return preheld.pressStartedMs != nil && newSides.contains(mask)
        case .modifierChord:
            return !modifierChordIsExact(in: currentFlags)
        default:
            return false
        }
    }

    private static func isTrackableNonFnKeyCode(_ keyCode: UInt16) -> Bool {
        ordinaryKeyCodeRange.contains(keyCode)
            && !HotkeyTrigger.isFnKeyCode(keyCode)
            && keyCode != capsLockKeyCode
    }

    private func reconcilePassiveFnKeyState() {
        guard trigger == .fn else { return }
        pressedNonFnKeyCodes = Set(
            Self.ordinaryKeyCodeRange.filter { keyCode in
                Self.isTrackableNonFnKeyCode(keyCode)
                    && !releaseObservedKeyCodes.contains(keyCode)
                    && passiveFnKeyStateProvider(keyCode)
            }
        )
    }

    private func passiveFnInputIsContaminated(flags: CGEventFlags) -> Bool {
        guard let fnMask = targetMask else { return true }
        let activeTrackedModifiers = flags.intersection(ModifierKeyMatcher.trackedModifierMasks)
        // Alpha Shift is a latched state, not proof that Caps Lock is held.
        // A physical Caps key is covered by the key ledger; transitions are
        // handled from changedKeyCode in modifierFlagsChangedOutputs.
        // Peer input is exempt only for a take already held; admission stays raw.
        let peerHeld = peerModifierFlags(in: flags, excluding: fnMask)
        let otherModifiers = activeTrackedModifiers.subtracting(fnMask).subtracting(peerHeld)
        let otherKeys = pressedNonFnKeyCodes.subtracting(claimedPeerKeyCodes)
        return !otherModifiers.isEmpty || !otherKeys.isEmpty
    }

    private func interruptPendingPassiveFnWindow() -> [HotkeyGestureController.Output] {
        guard activeRecordingMode == nil, gestureController.hasPendingTriggerPress else {
            return []
        }
        return gestureController.interrupted()
    }

    private func chordTriggerKeyUpOutputs(
        timestampMs: UInt64
    ) -> [HotkeyGestureController.Output] {
        guard triggerKeyIsPressed else { return [] }

        triggerKeyIsPressed = false
        let outputs = chordModifierReleased ? [] : gestureController.triggerReleased(timestampMs: timestampMs)
        chordModifierReleased = false
        return outputs
    }

    private func currentPhysicalTriggerKeyIsPressed() -> Bool {
        Self.physicalTriggerKeyIsPressed(trigger)
    }

    fileprivate static func physicalTriggerKeyIsPressed(_ trigger: HotkeyTrigger) -> Bool {
        guard trigger.kind == .keyCode || trigger.kind == .chord,
              let keyCode = trigger.keyCode else {
            return false
        }
        return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }

    @discardableResult
    private func syncModifierPressedState(flags: CGEventFlags? = nil, triggerPressed: Bool = false) -> CGEventFlags {
        guard let mask = targetMask else { return [] }

        let currentFlags = flags ?? physicalFlagsProvider()
        let newSides = preheld.observe(
            currentFlags, changedKeyCode: nil,
            timestampMs: Self.currentTimestampMs(), heldPeers: ownsHeldTake ? peerInput : .none
        )
        targetModifierWasPressed =
            triggerPressed
            || ModifierKeyMatcher.tracksModifierPress(
                flags: currentFlags, mask: mask, keyCode: trigger.modifierKeyCode,
                changedKeyCode: nil, previouslyPressed: false
            )
        previousModifierFlags = currentFlags

        if !targetModifierWasPressed {
            targetModifierGestureIsActive = false
            bareTap = true
        }
        return newSides
    }

    private func syncModifierChordPressedState(flags: CGEventFlags? = nil) {
        guard trigger.kind == .modifierChord else { return }

        let currentFlags = flags ?? physicalFlagsProvider()
        previousModifierFlags = currentFlags
        modifierChordRequiredWasPressed = ModifierKeyMatcher.modifierChordRequiredComponentsArePressed(
            trigger: trigger,
            flags: currentFlags
        )
        let exactPressed = ModifierKeyMatcher.modifierChordMatches(trigger: trigger, flags: currentFlags)
        modifierChordBlockedUntilRelease = modifierChordRequiredWasPressed && !exactPressed

        if !modifierChordRequiredWasPressed {
            modifierChordGestureIsActive = false
            bareTap = true
        }
    }

    private static func changedTrackedModifierKeyCodes(
        from previousFlags: CGEventFlags,
        to currentFlags: CGEventFlags,
        changedKeyCode: UInt16?
    ) -> Set<UInt16> {
        ModifierKeyMatcher.changedTrackedModifierKeyCodes(
            from: previousFlags,
            to: currentFlags,
            changedKeyCode: changedKeyCode
        )
    }

    private func handleOutputs(_ outputs: [HotkeyGestureController.Output]) {
        let recordingModeBeforeOutputs = activeRecordingMode
        rememberRecordingState(for: outputs)

        for output in outputs {
            switch output {
            case .startRecording(let mode):
                cancelStopTailTimer()
                AudioCaptureDiagnostics.append("dictation_hotkey_start mode=\(diagnosticMode(mode))")
                onStartRecording?(mode)
            case .stopRecording:
                handleStopRecordingOutput(recordingModeBeforeOutputs: recordingModeBeforeOutputs)
            case .cancelRecording:
                cancelStopTailTimer()
                onCancelRecording?()
            case .discardRecording(let showReadyPill):
                cancelStopTailTimer()
                onDiscardRecording?(showReadyPill)
            case .showReadyForSecondTap:
                onReadyForSecondTap?()
            case .escapeWhileIdle:
                onEscapeWhileIdle?()
            case .scheduleStartupDebounce(let milliseconds):
                scheduleStartupTimer(after: milliseconds)
            case .scheduleHoldWindow(let milliseconds):
                scheduleHoldTimer(after: milliseconds)
            case .cancelStartupDebounce:
                cancelStartupTimer()
            case .cancelHoldWindow:
                cancelHoldTimer()
            }
        }
    }

    private func handleStopRecordingOutput(
        recordingModeBeforeOutputs: FnKeyStateMachine.RecordingMode?
    ) {
        cancelStopTailTimer()
        guard recordingModeBeforeOutputs == .holdToTalk, holdToTalkStopTailMs > 0 else {
            AudioCaptureDiagnostics.append(
                "dictation_hotkey_stop mode=\(diagnosticMode(recordingModeBeforeOutputs)) tail_ms=0"
            )
            onStopRecording?()
            return
        }

        let tailMs = holdToTalkStopTailMs
        AudioCaptureDiagnostics.append(
            "dictation_hotkey_stop_tail_scheduled mode=hold_to_talk tail_ms=\(tailMs)"
        )
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stopTailTimer = nil
            AudioCaptureDiagnostics.append(
                "dictation_hotkey_stop_tail_fired mode=hold_to_talk tail_ms=\(tailMs)"
            )
            self.onStopRecording?()
        }
        stopTailTimer = timer
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .milliseconds(tailMs),
            execute: timer
        )
        onStopPending?()
    }

    private func diagnosticMode(_ mode: FnKeyStateMachine.RecordingMode?) -> String {
        switch mode {
        case .holdToTalk:
            return "hold_to_talk"
        case .persistent:
            return "persistent"
        case nil:
            return "unknown"
        }
    }

    private func rememberRecordingState(for outputs: [HotkeyGestureController.Output]) {
        for output in outputs {
            switch output {
            case .startRecording(let mode):
                activeRecordingMode = mode
            case .stopRecording, .cancelRecording, .discardRecording:
                activeRecordingMode = nil
            default:
                break
            }
        }
    }

    private enum GestureTimer {
        case startup, hold
    }

    private func timerElapsed(
        _ timer: GestureTimer, flags suppliedFlags: CGEventFlags? = nil, continuousDelivery: Bool? = nil
    ) -> [HotkeyGestureController.Output] {
        // A release can be missed before the event tap recovers. Check the
        // live snapshot without consuming events still queued for delivery.
        if gestureController.hasPendingTriggerPress,
            trigger.kind == .modifierChord || (trigger.kind == .modifier && trigger != .fn)
        {
            guard !preheld.awaitingReleaseEvent else { return interruptModifierGesture() }
            let flags = suppliedFlags ?? physicalFlagsProvider()
            let pressed = currentPhysicalTriggerIsPressed(flags: flags, triggerKeyPressed: false)
            if gestureMode == .doubleTapAndHold, preheld.pressStartedMs != nil || !pressed {
                let continuous =
                    continuousDelivery
                    ?? backgroundTap?.hasContinuousDelivery(afterProcessing: processedInterruptions) ?? true
                guard continuous else { return interruptModifierGesture() }
                if !pressed {
                    // A timer can see key-up ahead of the event carrying its timestamp.
                    // Never start or promote capture from this incomplete snapshot.
                    let pendingBareTap =
                        timer == .startup && !ownsHeldTake && preheld.pressStartedMs == nil
                        && targetMask.map { !flags.contains($0) } == true
                    let clean =
                        trigger.kind == .modifierChord
                        ? cleanChordRelease(in: flags) : !recoveredTriggerIsContaminated(flags: flags)
                    guard clean, pendingBareTap || (timer == .hold && ownsHeldTake) else {
                        return interruptModifierGesture()
                    }
                    preheld.awaitingReleaseEvent = true
                    return [.scheduleHoldWindow(milliseconds: 100)]
                }
            }
            guard pressed, !recoveredTriggerIsContaminated(flags: flags) else { return interruptModifierGesture() }
            if preheld.pressStartedMs != nil {
                let newSides = preheld.observeTimer(
                    flags, at: Self.currentTimestampMs(), heldPeers: ownsHeldTake ? peerInput : .none
                )
                guard newSides.isEmpty else { return interruptModifierGesture() }
            }
        }
        switch timer {
        case .startup: return gestureController.startupDebounceElapsed()
        case .hold: return gestureController.holdWindowElapsed()
        }
    }

    private func scheduleStartupTimer(after milliseconds: Int) {
        startupTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handleOutputs(self.timerElapsed(.startup))
        }
        startupTimer = timer
        scheduleGestureTimer(timer, after: milliseconds)
    }

    private func scheduleHoldTimer(after milliseconds: Int) {
        holdTimer?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.handleOutputs(self.timerElapsed(.hold))
        }
        holdTimer = timer
        scheduleGestureTimer(timer, after: milliseconds)
    }

    private func scheduleGestureTimer(_ timer: DispatchWorkItem, after milliseconds: Int) {
        let due = DispatchTime.now() + .milliseconds(milliseconds)
        guard trigger.kind == .modifierChord || (trigger.kind == .modifier && trigger != .fn) else {
            DispatchQueue.main.asyncAfter(deadline: due, execute: timer)
            return
        }
        // A delayed deadline can run ahead of a timestamped release already
        // queued by the tap. Let that event cancel the work before sampling.
        let deadline = DispatchWorkItem {
            DispatchQueue.main.async(execute: timer)
        }
        DispatchQueue.main.asyncAfter(deadline: due, execute: deadline)
    }

    private func cancelStopTailTimer() {
        guard let timer = stopTailTimer else { return }
        timer.cancel()
        stopTailTimer = nil
        onStopPendingCancelled?()
    }

    /// Bare Fn refused because another key or modifier reads as held. Key
    /// codes only, never characters.
    private func logFnAdmissionRejected(flags: CGEventFlags) {
        let heldKeyCodes = pressedNonFnKeyCodes.sorted().map(String.init).joined(separator: ",")
        let otherModifiers = flags.intersection(ModifierKeyMatcher.trackedModifierMasks)
            .subtracting(targetMask ?? [])
        AudioCaptureDiagnostics.append(
            "dictation_hotkey_fn_rejected held_keycodes=[\(heldKeyCodes)] other_modifiers=0x\(String(otherModifiers.rawValue, radix: 16)) key_state_source=hid"
        )
    }

    /// A trigger release that cannot stop a live hold-to-talk take.
    private func logReleaseIgnoredIfRecording() {
        guard activeRecordingMode == .holdToTalk else { return }
        AudioCaptureDiagnostics.append("dictation_hotkey_release_ignored mode=hold_to_talk reason=gesture_inactive")
    }

    private func cancelStartupTimer() {
        startupTimer?.cancel()
        startupTimer = nil
    }

    private func cancelHoldTimer() {
        holdTimer?.cancel()
        holdTimer = nil
    }
}

/// A keyboard event copied out of the tap callback so the main thread can
/// process it after the callback has returned.
struct KeyEventSnapshot: Sendable {
    let type: CGEventType
    let keyCode: Int64
    let flags: CGEventFlags
    let timestamp: CGEventTimestamp

    init?(type: CGEventType, event: CGEvent) {
        // Filter before either swallowing or gesture/release bookkeeping. Our
        // own keyUp is not evidence that a real held key was released.
        guard !AppGeneratedEventMarker.isMarked(event) else { return nil }
        self.init(
            type: type,
            keyCode: event.getIntegerValueField(.keyboardEventKeycode),
            flags: event.flags,
            timestamp: event.timestamp
        )
    }

    init(type: CGEventType, keyCode: Int64, flags: CGEventFlags, timestamp: CGEventTimestamp) {
        self.type = type
        self.keyCode = keyCode
        self.flags = flags
        self.timestamp = timestamp
    }
}

private extension HotkeyTrigger {
    func matchesModifierKeyCode(_ code: UInt16) -> Bool {
        if let modifierKeyCode { return code == modifierKeyCode }
        return Self.modifierName(forKeyCode: code) == modifierName
    }
}

fileprivate enum HotkeyTapEvent: Sendable {
    case key(KeyEventSnapshot)
    case tapReenabled
}

/// Tap-thread half of a running `HotkeyManager` tap: consumes what the
/// trigger owns and forwards every event to the main queue in order.
private final class HotkeyTapRelay: @unchecked Sendable {
    private let generation: UInt64
    private let trigger: HotkeyTrigger

    // Modifier and modifier-only chord listeners need queued input if main replaces
    // the tap. Never hold this lock while running gesture or app callbacks.
    private let pendingLock = NSLock()
    private var pending: ArraySlice<HotkeyTapEvent> = []
    var pendingModifierEvents: ArraySlice<HotkeyTapEvent> { pendingLock.withLock { pending } }

    /// Tap thread only.
    private var filter: HotkeyTapFilter
    /// Read on the main thread only.
    private weak var manager: HotkeyManager?

    init(manager: HotkeyManager, generation: UInt64, trigger: HotkeyTrigger) {
        self.manager = manager
        self.generation = generation
        self.trigger = trigger
        self.filter = HotkeyTapFilter(trigger: trigger)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            filter.tapReenabled(triggerKeyPressed: HotkeyManager.physicalTriggerKeyIsPressed(trigger))
            forward(.tapReenabled)
            return Unmanaged.passUnretained(event)
        }

        guard let snapshot = KeyEventSnapshot(type: type, event: event) else {
            return Unmanaged.passUnretained(event)
        }
        let shouldSwallow = filter.shouldSwallow(
            type: type,
            keyCode: UInt16(truncatingIfNeeded: snapshot.keyCode),
            flags: snapshot.flags.rawValue
        )
        forward(.key(snapshot))
        return shouldSwallow ? nil : Unmanaged.passUnretained(event)
    }

    func forward(_ tapEvent: HotkeyTapEvent) {
        let tracked = trigger.kind == .modifierChord || (trigger.kind == .modifier && trigger != .fn)
        if tracked { pendingLock.withLock { pending.append(tapEvent) } }
        DispatchQueue.main.async { [self] in
            guard let manager, manager.isCurrentTap(generation) else { return }
            if tracked {
                pendingLock.withLock {
                    pending.removeFirst()
                    if pending.isEmpty { pending = [] }
                }
            }
            manager.process(tapEvent)
        }
    }
}
