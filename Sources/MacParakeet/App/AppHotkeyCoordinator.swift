import AppKit
import MacParakeetCore
import MacParakeetViewModels

@MainActor
final class AppHotkeyCoordinator {
    static let holdToTalkStopTailMs = 200

    private let settingsViewModel: SettingsViewModel
    private let onStartDictation: (FnKeyStateMachine.RecordingMode, Bool?) -> Bool
    private let onStopDictation: () -> Void
    private let onStopDictationPending: () -> Void
    private let onStopDictationPendingCancelled: () -> Void
    private let onCancelDictation: () -> Void
    private let onDiscardRecording: (Bool) -> Void
    private let onReadyForSecondTap: () -> Void
    private let onEscapeWhileIdle: () -> Void
    private let onToggleMeetingRecording: () -> Void
    private let onTriggerFileTranscription: () -> Void
    private let onTriggerYouTubeTranscription: () -> Void
    private let onDictationHotkeyManagersChanged: ([HotkeyManager]) -> Void
    private let onAnyHotkeyEnabled: () -> Void
    private let onHotkeyUnavailable: () -> Void
    private let onHotkeyConflict: (HotkeyTrigger, [HotkeyTrigger]) -> Void
    private let dictationRecordingModeProvider: () -> FnKeyStateMachine.RecordingMode?

    private var dictationHotkeyEntries: [(spec: DictationHotkeyPlan.Spec, manager: HotkeyManager)] = []
    private weak var escapeHotkeyManager: HotkeyManager?
    private var activeDictationHotkey: DictationHotkeyPlan.Spec? {
        didSet { suspendedModifiers = nil }
    }
    private var suspendedModifiers: PreheldModifiers?
    private var meetingHotkeyManager: GlobalShortcutManager?
    private var fileTranscriptionHotkeyManager: GlobalShortcutManager?
    private var youtubeTranscriptionHotkeyManager: GlobalShortcutManager?
    /// Count of active `HotkeyRecorderView` sessions that have asked for the
    /// global CGEvent taps to stand down so the recorder can capture the
    /// user's keyDown. Reaches > 1 only across pathological re-entry — the
    /// counter exists so balanced suspend/resume calls never desync the
    /// underlying taps.
    private var suspendCount = 0

    init(
        settingsViewModel: SettingsViewModel,
        onStartDictation: @escaping (FnKeyStateMachine.RecordingMode, Bool?) -> Bool,
        onStopDictation: @escaping () -> Void,
        onStopDictationPending: @escaping () -> Void = {},
        onStopDictationPendingCancelled: @escaping () -> Void = {},
        onCancelDictation: @escaping () -> Void,
        onDiscardRecording: @escaping (Bool) -> Void,
        onReadyForSecondTap: @escaping () -> Void,
        onEscapeWhileIdle: @escaping () -> Void,
        onToggleMeetingRecording: @escaping () -> Void,
        onTriggerFileTranscription: @escaping () -> Void,
        onTriggerYouTubeTranscription: @escaping () -> Void,
        onDictationHotkeyManagersChanged: @escaping ([HotkeyManager]) -> Void,
        onAnyHotkeyEnabled: @escaping () -> Void,
        onHotkeyUnavailable: @escaping () -> Void,
        onHotkeyConflict: @escaping (HotkeyTrigger, [HotkeyTrigger]) -> Void,
        dictationRecordingModeProvider: @escaping () -> FnKeyStateMachine.RecordingMode? = { nil }
    ) {
        self.settingsViewModel = settingsViewModel
        self.onStartDictation = onStartDictation
        self.onStopDictation = onStopDictation
        self.onStopDictationPending = onStopDictationPending
        self.onStopDictationPendingCancelled = onStopDictationPendingCancelled
        self.onCancelDictation = onCancelDictation
        self.onDiscardRecording = onDiscardRecording
        self.onReadyForSecondTap = onReadyForSecondTap
        self.onEscapeWhileIdle = onEscapeWhileIdle
        self.onToggleMeetingRecording = onToggleMeetingRecording
        self.onTriggerFileTranscription = onTriggerFileTranscription
        self.onTriggerYouTubeTranscription = onTriggerYouTubeTranscription
        self.onDictationHotkeyManagersChanged = onDictationHotkeyManagersChanged
        self.onAnyHotkeyEnabled = onAnyHotkeyEnabled
        self.onHotkeyUnavailable = onHotkeyUnavailable
        self.onHotkeyConflict = onHotkeyConflict
        self.dictationRecordingModeProvider = dictationRecordingModeProvider
    }

    var hotkeyMenuTitle: String {
        Self.menuTitle(
            handsFree: settingsViewModel.hotkeyTrigger,
            pushToTalk: settingsViewModel.pushToTalkHotkeyTrigger,
            aiPolish: settingsViewModel.dictationAIPolishHotkeyTrigger,
            alternateHandsFree: settingsViewModel.alternateHandsFreeHotkeyTrigger,
            alternatePushToTalk: settingsViewModel.alternatePushToTalkHotkeyTrigger
        )
    }

    struct DictationHotkeyPlan: Equatable {
        struct Spec: Equatable {
            let trigger: HotkeyTrigger
            let gestureMode: HotkeyGestureController.Mode
            let startupDebounceMs: Int
            let holdToTalkStopTailMs: Int
            let aiFormatterEnabled: Bool?

            init(
                trigger: HotkeyTrigger,
                gestureMode: HotkeyGestureController.Mode,
                startupDebounceMs: Int = FnKeyStateMachine.defaultStartupDebounceMs,
                holdToTalkStopTailMs: Int = 0,
                aiFormatterEnabled: Bool? = nil
            ) {
                self.trigger = trigger
                self.gestureMode = gestureMode
                self.startupDebounceMs = startupDebounceMs
                self.holdToTalkStopTailMs = max(0, holdToTalkStopTailMs)
                self.aiFormatterEnabled = aiFormatterEnabled
            }
        }

        struct Conflict: Equatable {
            let trigger: HotkeyTrigger
            let conflicts: [HotkeyTrigger]
        }

        let specs: [Spec]
        let conflict: Conflict?
    }

    typealias HotkeyConflictCandidate = HotkeyConflictPolicy.Candidate

    static func menuTitle(for trigger: HotkeyTrigger) -> String {
        menuTitle(handsFree: trigger, pushToTalk: trigger)
    }

    static func menuTitle(
        handsFree: HotkeyTrigger,
        pushToTalk: HotkeyTrigger,
        aiPolish: HotkeyTrigger = .disabled,
        alternateHandsFree: HotkeyTrigger = .disabled,
        alternatePushToTalk: HotkeyTrigger = .disabled
    ) -> String {
        if !alternateHandsFree.isDisabled || !alternatePushToTalk.isDisabled {
            let alternate = menuTitle(handsFree: alternateHandsFree, pushToTalk: alternatePushToTalk)
            if handsFree.isDisabled && pushToTalk.isDisabled && aiPolish.isDisabled { return alternate }
            return menuTitle(handsFree: handsFree, pushToTalk: pushToTalk, aiPolish: aiPolish) + " · " + alternate
        }
        if handsFree.isDisabled && pushToTalk.isDisabled {
            if !aiPolish.isDisabled {
                return "AI polish: Tap \(aiPolish.displayName)"
            }
            return "Dictation Shortcuts: Disabled"
        }
        if HotkeyTrigger.isSharedDictationGesture(handsFree: handsFree, pushToTalk: pushToTalk) {
            return "Dictation: Hold \(pushToTalk.displayName) / Double-tap \(handsFree.displayName)"
        }
        if handsFree.overlaps(with: pushToTalk) {
            let conflictName =
                handsFree == pushToTalk
                ? handsFree.displayName
                : "\(handsFree.displayName) / \(pushToTalk.displayName)"
            return "Dictation Shortcuts: Conflict on \(conflictName)"
        }
        if handsFree.isDisabled {
            return "Push-to-talk: Hold \(pushToTalk.displayName)"
        }
        if pushToTalk.isDisabled {
            return "Hands-free: Tap \(handsFree.displayName)"
        }
        return "Dictation: Hold \(pushToTalk.displayName) / Tap \(handsFree.displayName)"
    }

    static func dictationHotkeyPlan(
        handsFree: HotkeyTrigger,
        pushToTalk: HotkeyTrigger,
        aiPolish: HotkeyTrigger = .disabled,
        alternateHandsFree: HotkeyTrigger = .disabled,
        alternatePushToTalk: HotkeyTrigger = .disabled
    ) -> DictationHotkeyPlan {
        var plan = primaryDictationHotkeyPlan(handsFree: handsFree, pushToTalk: pushToTalk, aiPolish: aiPolish)
        let alternate = primaryDictationHotkeyPlan(handsFree: alternateHandsFree, pushToTalk: alternatePushToTalk)
        let otherPair = plan.specs.map(\.trigger)
        for spec in alternate.specs { plan = appending(spec, to: plan, rejectingChordKeysOf: otherPair) }
        return holdingBareFnForChords(
            DictationHotkeyPlan(specs: plan.specs, conflict: plan.conflict ?? alternate.conflict))
    }

    private static func primaryDictationHotkeyPlan(
        handsFree handsFreeTrigger: HotkeyTrigger,
        pushToTalk pushToTalkTrigger: HotkeyTrigger,
        aiPolish aiPolishTrigger: HotkeyTrigger = .disabled
    ) -> DictationHotkeyPlan {
        let base: DictationHotkeyPlan
        if !handsFreeTrigger.isDisabled || !pushToTalkTrigger.isDisabled {
            if HotkeyTrigger.isSharedDictationGesture(
                handsFree: handsFreeTrigger,
                pushToTalk: pushToTalkTrigger
            ) {
                base = DictationHotkeyPlan(
                    specs: [
                        DictationHotkeyPlan.Spec(
                            trigger: handsFreeTrigger,
                            gestureMode: .doubleTapAndHold,
                            holdToTalkStopTailMs: holdToTalkStopTailMs
                        )
                    ],
                    conflict: nil
                )
            } else if !handsFreeTrigger.isDisabled, !pushToTalkTrigger.isDisabled,
                handsFreeTrigger.overlaps(with: pushToTalkTrigger)
            {
                base = DictationHotkeyPlan(
                    specs: [
                        DictationHotkeyPlan.Spec(
                            trigger: handsFreeTrigger,
                            gestureMode: .singleTapToggle
                        )
                    ],
                    conflict: DictationHotkeyPlan.Conflict(
                        trigger: pushToTalkTrigger,
                        conflicts: [handsFreeTrigger]
                    )
                )
            } else {
                var specs: [DictationHotkeyPlan.Spec] = []
                if !handsFreeTrigger.isDisabled {
                    specs.append(
                        DictationHotkeyPlan.Spec(
                            trigger: handsFreeTrigger,
                            gestureMode: .singleTapToggle
                        )
                    )
                }
                if !pushToTalkTrigger.isDisabled {
                    specs.append(
                        DictationHotkeyPlan.Spec(
                            trigger: pushToTalkTrigger,
                            gestureMode: .holdOnly,
                            holdToTalkStopTailMs: holdToTalkStopTailMs
                        )
                    )
                }
                base = DictationHotkeyPlan(specs: specs, conflict: nil)
            }
        } else {
            base = DictationHotkeyPlan(specs: [], conflict: nil)
        }

        return appending(
            DictationHotkeyPlan.Spec(
                trigger: aiPolishTrigger,
                gestureMode: .singleTapToggle,
                aiFormatterEnabled: true
            ),
            to: base
        )
    }

    /// `otherPair` lists triggers the spec may not share a chord's terminal key
    /// with, even when their modifiers differ (see `HotkeyTrigger.sharesChordKey`).
    private static func appending(
        _ spec: DictationHotkeyPlan.Spec,
        to plan: DictationHotkeyPlan,
        rejectingChordKeysOf otherPair: [HotkeyTrigger] = []
    ) -> DictationHotkeyPlan {
        guard !spec.trigger.isDisabled else { return plan }
        let conflicting = plan.specs.map(\.trigger).filter {
            spec.trigger.overlaps(with: $0) || (otherPair.contains($0) && spec.trigger.sharesChordKey(with: $0))
        }
        if !conflicting.isEmpty {
            return DictationHotkeyPlan(
                specs: plan.specs,
                conflict: plan.conflict
                    ?? DictationHotkeyPlan.Conflict(
                        trigger: spec.trigger,
                        conflicts: conflicting
                    )
            )
        }
        var specs = plan.specs
        specs.append(spec)
        return DictationHotkeyPlan(specs: specs, conflict: plan.conflict)
    }

    /// Bare Fn is also the first key of every Fn chord, so a held Fn take must
    /// outwait the tap threshold before starting or it suppresses the chord.
    /// Check every accepted shortcut: the primary and additional pairs, and AI
    /// polish, run as separate managers that cannot see each other.
    private static func holdingBareFnForChords(_ plan: DictationHotkeyPlan) -> DictationHotkeyPlan {
        let hasFnChord = plan.specs.contains {
            $0.trigger.kind == .chord && $0.trigger.chordModifiers?.contains("fn") == true
        }
        guard hasFnChord else { return plan }
        let specs = plan.specs.map { spec -> DictationHotkeyPlan.Spec in
            guard spec.trigger.kind == .modifier, spec.trigger.modifierName == "fn",
                spec.gestureMode == .holdOnly || spec.gestureMode == .doubleTapAndHold
            else { return spec }
            return DictationHotkeyPlan.Spec(
                trigger: spec.trigger,
                gestureMode: spec.gestureMode,
                startupDebounceMs: FnKeyStateMachine.defaultTapThresholdMs,
                holdToTalkStopTailMs: spec.holdToTalkStopTailMs,
                aiFormatterEnabled: spec.aiFormatterEnabled
            )
        }
        return DictationHotkeyPlan(specs: specs, conflict: plan.conflict)
    }

    func setupDictationHotkeys() {
        let plan = Self.dictationHotkeyPlan(
            handsFree: settingsViewModel.hotkeyTrigger,
            pushToTalk: settingsViewModel.pushToTalkHotkeyTrigger,
            aiPolish: settingsViewModel.dictationAIPolishHotkeyTrigger,
            alternateHandsFree: settingsViewModel.alternateHandsFreeHotkeyTrigger,
            alternatePushToTalk: settingsViewModel.alternatePushToTalkHotkeyTrigger
        )
        setupDictationHotkeys(plan: plan) { $0.installEventTap() }
    }

    func setupDictationHotkeys(plan: DictationHotkeyPlan, installTap: (HotkeyManager) -> Bool) {
        let queued = stopDictationHotkeys(replacing: true)
        var installationFailed = false
        let activeRecordingMode = dictationRecordingModeProvider()
        if activeRecordingMode == nil {
            activeDictationHotkey = nil
        }
        var resuming: [HotkeyManager] = []
        let entries: [(spec: DictationHotkeyPlan.Spec, manager: HotkeyManager)] = plan.specs.compactMap { spec in
            guard !spec.trigger.isDisabled else { return nil }
            let shouldResume = Self.shouldResumeDictationHotkey(
                spec, activeMode: activeRecordingMode, activeHotkey: activeDictationHotkey)
            let manager = makeDictationHotkeyManager(
                spec: spec, in: plan, resumeMode: shouldResume ? activeRecordingMode : nil)
            guard installTap(manager) else {
                installationFailed = true
                return nil
            }
            if shouldResume {
                resuming.append(manager)
            } else {
                manager.reconcileKeyboardState()
                if activeRecordingMode != nil { manager.suppressUntilReset() }
            }
            onAnyHotkeyEnabled()
            return (spec: spec, manager: manager)
        }
        // A rebind and an installation failure both leave a held take
        // without a listener to handle its release.
        let installed = DictationHotkeyPlan(specs: entries.map(\.spec), conflict: plan.conflict)
        let heldTakeLostItsOwner = !Self.heldOwnerSurvivesRefresh(
            activeDictationHotkey, activeMode: activeRecordingMode, in: installed)
        suspendedModifiers = nil
        dictationHotkeyEntries = entries
        let managers = entries.map(\.manager)
        configureEscapeHandling(managers, preferred: resuming.first)
        onDictationHotkeyManagersChanged(managers)

        // Recovery can synchronously stop a take or enter the Undo countdown.
        // Publish every listener first so that transition reaches all peers.
        if case .cancel = queued {
            activeDictationHotkey = nil
            onCancelDictation()
        } else if heldTakeLostItsOwner {
            activeDictationHotkey = nil
            resetDictationHotkeyGestures()
            onStopDictation()
        } else {
            for manager in resuming {
                guard dictationRecordingModeProvider() == activeRecordingMode else { break }
                if case .stop = queued {
                    manager.finishQueuedHoldRelease()
                    break
                }
                manager.reconcileKeyboardState()
            }
        }
        // Both callbacks can present modal alerts. Resolve the take first.
        if installationFailed { onHotkeyUnavailable() }
        if let conflict = plan.conflict {
            onHotkeyConflict(conflict.trigger, conflict.conflicts)
        }
    }

    @discardableResult
    private func stopDictationHotkeys(replacing: Bool = false) -> HotkeyManager.RefreshDecision? {
        guard !dictationHotkeyEntries.isEmpty else { return nil }
        var decision: HotkeyManager.RefreshDecision?
        for entry in dictationHotkeyEntries {
            if entry.spec.trigger == activeDictationHotkey?.trigger
                || entry.manager.hasProvisionalHoldRequiringContinuity
            {
                decision = entry.manager.stopForRefresh()
            } else {
                entry.manager.stop()
            }
        }
        dictationHotkeyEntries = []
        onDictationHotkeyManagersChanged([])
        switch decision {
        case .discard:
            activeDictationHotkey = nil
            onDiscardRecording(false)
        case .cancel:
            if replacing { return decision }
            activeDictationHotkey = nil
            onCancelDictation()
        case .stop where replacing:
            // Let the new owner start its normal tail once it is installed.
            return decision
        case .stop, .finishPendingStop:
            activeDictationHotkey = nil
            onStopDictation()
        case .resume(let modifiers):
            suspendedModifiers = modifiers
        case nil:
            break
        }
        return nil
    }

    /// Every accepted shortcut in `plan` other than `spec` is a peer: its input
    /// must not interrupt a take that `spec` holds.
    func makeDictationHotkeyManager(
        spec: DictationHotkeyPlan.Spec,
        in plan: DictationHotkeyPlan,
        resumeMode: FnKeyStateMachine.RecordingMode? = nil
    ) -> HotkeyManager {
        let manager = HotkeyManager(
            trigger: spec.trigger,
            gestureMode: spec.gestureMode,
            startupDebounceMs: spec.startupDebounceMs,
            holdToTalkStopTailMs: spec.holdToTalkStopTailMs,
            peerTriggers: plan.specs.map(\.trigger).filter { $0 != spec.trigger }
        )
        manager.onStartRecording = { [weak self, weak manager] mode in
            guard let manager else { return }
            guard let self else { manager.resetToIdle(); return }
            self.handleDictationHotkeyStart(manager: manager, spec: spec, mode: mode)
        }
        manager.onStopRecording = { [weak self] in
            self?.activeDictationHotkey = nil
            self?.resetDictationHotkeyGestures()
            self?.onStopDictation()
        }
        manager.onStopPending = { [weak self] in
            self?.onStopDictationPending()
        }
        manager.onStopPendingCancelled = { [weak self] in
            self?.onStopDictationPendingCancelled()
        }
        manager.onCancelRecording = { [weak self] in
            self?.activeDictationHotkey = nil
            self?.onCancelDictation()
        }
        manager.onDiscardRecording = { [weak self, weak manager] showReadyPill in
            guard let self else { return }
            self.activeDictationHotkey = nil
            if let manager {
                self.releaseOtherDictationHotkeys(owner: manager)
            }
            self.onDiscardRecording(showReadyPill)
        }
        manager.onReadyForSecondTap = { [weak self] in
            self?.onReadyForSecondTap()
        }
        manager.onEscapeWhileIdle = { [weak self] in
            self?.onEscapeWhileIdle()
        }
        manager.shouldCancelOnEscape = {
            UserDefaultsAppRuntimePreferences.escapeCancelsDictation()
        }
        // Restore only the confirmed owner's original exemptions before
        // reconciling the replacement listener with the keyboard.
        if resumeMode == .holdToTalk, let suspendedModifiers, let owner = activeDictationHotkey,
            Self.shouldResumeDictationHotkey(spec, activeMode: resumeMode, activeHotkey: owner)
        {
            manager.resumeConfirmedHold(with: suspendedModifiers)
            self.suspendedModifiers = nil
        } else if let resumeMode {
            manager.resumeRecording(mode: resumeMode)
        }
        return manager
    }

    func handleDictationHotkeyStart(
        manager: HotkeyManager,
        spec: DictationHotkeyPlan.Spec,
        mode: FnKeyStateMachine.RecordingMode
    ) {
        guard onStartDictation(mode, spec.aiFormatterEnabled) else {
            // The gesture controller has already entered recording mode.
            // A refused start must leave the next press able to start a take.
            manager.resetToIdle()
            return
        }
        suppressOtherDictationHotkeys(activeManager: manager)
        // A rapid restart can reset the previous take's hotkey state while
        // handling onStartDictation. Record this take's owner afterward.
        activeDictationHotkey = spec
        escapeHotkeyManager = manager
    }

    /// Keep one Escape dispatcher through the cancel countdown, even though
    /// the flow clears recording ownership when it enters that countdown.
    func configureEscapeHandling(_ managers: [HotkeyManager], preferred: HotkeyManager? = nil) {
        escapeHotkeyManager = preferred ?? managers.first
        for manager in managers {
            manager.shouldDispatchEscape = { [weak self, weak manager] in
                guard let self, let manager else { return false }
                return self.escapeHotkeyManager === manager
            }
        }
    }

    private func suppressOtherDictationHotkeys(activeManager: HotkeyManager) {
        for entry in dictationHotkeyEntries where entry.manager !== activeManager {
            entry.manager.suppressUntilReset()
        }
    }

    private func releaseOtherDictationHotkeys(owner: HotkeyManager) {
        for entry in dictationHotkeyEntries where entry.manager !== owner {
            entry.manager.resetToIdle()
        }
    }

    private func resetDictationHotkeyGestures() {
        dictationHotkeyEntries.forEach { $0.manager.resetToIdle() }
    }

    func setupMeetingHotkey() {
        guard AppFeatures.meetingRecordingEnabled else {
            meetingHotkeyManager = nil
            return
        }
        meetingHotkeyManager = startAuxiliaryHotkey(
            trigger: settingsViewModel.meetingHotkeyTrigger,
            conflicts: [
                .init(settingsViewModel.hotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.pushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternateHandsFreeHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternatePushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.fileTranscriptionHotkeyTrigger),
                .init(settingsViewModel.youtubeTranscriptionHotkeyTrigger),
                .init(settingsViewModel.dictationAIPolishHotkeyTrigger, mode: .bareModifierDictation),
            ],
            onTrigger: { [weak self] in
                self?.onToggleMeetingRecording()
            }
        )
    }

    func setupFileTranscriptionHotkey() {
        fileTranscriptionHotkeyManager = startAuxiliaryHotkey(
            trigger: settingsViewModel.fileTranscriptionHotkeyTrigger,
            conflicts: [
                .init(settingsViewModel.hotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.pushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternateHandsFreeHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternatePushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.meetingHotkeyTrigger),
                .init(settingsViewModel.youtubeTranscriptionHotkeyTrigger),
                .init(settingsViewModel.dictationAIPolishHotkeyTrigger, mode: .bareModifierDictation),
            ],
            onTrigger: { [weak self] in
                self?.onTriggerFileTranscription()
            }
        )
    }

    func setupYouTubeTranscriptionHotkey() {
        youtubeTranscriptionHotkeyManager = startAuxiliaryHotkey(
            trigger: settingsViewModel.youtubeTranscriptionHotkeyTrigger,
            conflicts: [
                .init(settingsViewModel.hotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.pushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternateHandsFreeHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.alternatePushToTalkHotkeyTrigger, mode: .bareModifierDictation),
                .init(settingsViewModel.meetingHotkeyTrigger),
                .init(settingsViewModel.fileTranscriptionHotkeyTrigger),
                .init(settingsViewModel.dictationAIPolishHotkeyTrigger, mode: .bareModifierDictation),
            ],
            onTrigger: { [weak self] in
                self?.onTriggerYouTubeTranscription()
            }
        )
    }

    /// Shared setup for auxiliary (non-dictation) hotkeys: disabled-check,
    /// conflict-check against all other configured triggers, start via
    /// `GlobalShortcutManager`, and surface the availability callback.
    private func startAuxiliaryHotkey(
        trigger: HotkeyTrigger,
        conflicts: [HotkeyConflictCandidate],
        onTrigger: @escaping @MainActor () -> Void
    ) -> GlobalShortcutManager? {
        guard !trigger.isDisabled else { return nil }
        let overlappingTriggers = Self.uniqueTriggers(
            Self.conflictingTriggers(for: trigger, among: conflicts)
        )
        if !overlappingTriggers.isEmpty {
            onHotkeyConflict(trigger, overlappingTriggers)
            return nil
        }

        let manager = GlobalShortcutManager(trigger: trigger)
        manager.onTrigger = {
            Task { @MainActor in
                onTrigger()
            }
        }

        if manager.start() {
            onAnyHotkeyEnabled()
            return manager
        } else {
            onHotkeyUnavailable()
            return nil
        }
    }

    static func conflictingTriggers(
        for trigger: HotkeyTrigger,
        among conflicts: [HotkeyConflictCandidate]
    ) -> [HotkeyTrigger] {
        HotkeyConflictPolicy.conflictingTriggers(for: trigger, among: conflicts)
    }

    private static func uniqueTriggers(_ triggers: [HotkeyTrigger]) -> [HotkeyTrigger] {
        var unique: [HotkeyTrigger] = []
        for trigger in triggers where !unique.contains(trigger) {
            unique.append(trigger)
        }
        return unique
    }

    static func resumeMode(
        _ activeMode: FnKeyStateMachine.RecordingMode?,
        for gestureMode: HotkeyGestureController.Mode
    ) -> FnKeyStateMachine.RecordingMode? {
        HotkeyManager.resumeMode(activeMode, for: gestureMode)
    }

    static func shouldSuppressPeer(
        _ activeMode: FnKeyStateMachine.RecordingMode?,
        for gestureMode: HotkeyGestureController.Mode
    ) -> Bool {
        HotkeyManager.shouldSuppressPeer(activeMode, for: gestureMode)
    }

    static func shouldResumeDictationHotkey(
        _ spec: DictationHotkeyPlan.Spec,
        activeMode: FnKeyStateMachine.RecordingMode?,
        activeHotkey: DictationHotkeyPlan.Spec?
    ) -> Bool {
        guard resumeMode(activeMode, for: spec.gestureMode) != nil else { return false }
        guard let activeHotkey else {
            // Recordings started outside a shortcut keep the existing regular
            // dictation behavior; specialized shortcuts cannot take over it.
            return spec.aiFormatterEnabled != true
        }
        if activeMode == .holdToTalk {
            return spec.trigger == activeHotkey.trigger && spec.aiFormatterEnabled == activeHotkey.aiFormatterEnabled
        }
        return spec.aiFormatterEnabled == activeHotkey.aiFormatterEnabled
    }

    /// A held take's shortcut can be rebound mid-take. False when no spec in
    /// the refreshed plan can resume the take, so nothing would see its release.
    static func heldOwnerSurvivesRefresh(
        _ owner: DictationHotkeyPlan.Spec?,
        activeMode: FnKeyStateMachine.RecordingMode?,
        in plan: DictationHotkeyPlan
    ) -> Bool {
        guard activeMode == .holdToTalk, let owner else { return true }
        return plan.specs.contains { shouldResumeDictationHotkey($0, activeMode: .holdToTalk, activeHotkey: owner) }
    }

    func syncDictationHotkeyRecordingMode(_ mode: FnKeyStateMachine.RecordingMode) {
        if let dispatcher = Self.syncDictationHotkeyManagers(
            dictationHotkeyEntries,
            mode: mode,
            activeHotkey: activeDictationHotkey
        ) {
            escapeHotkeyManager = dispatcher
        }
    }

    @discardableResult
    static func syncDictationHotkeyManagers(
        _ entries: [(spec: DictationHotkeyPlan.Spec, manager: HotkeyManager)],
        mode: FnKeyStateMachine.RecordingMode,
        activeHotkey: DictationHotkeyPlan.Spec?
    ) -> HotkeyManager? {
        var dispatcher: HotkeyManager?
        for entry in entries {
            if shouldResumeDictationHotkey(entry.spec, activeMode: mode, activeHotkey: activeHotkey) {
                entry.manager.syncRecordingMode(mode)
                if dispatcher == nil { dispatcher = entry.manager }
            } else {
                entry.manager.suppressUntilReset()
            }
        }
        return dispatcher
    }

    func clearActiveDictationHotkey() {
        activeDictationHotkey = nil
    }

    func refreshAllHotkeys() {
        // While a recorder is active, the SettingsViewModel observer can race
        // us — skip and rely on `resume()` to rebuild from current settings.
        guard suspendCount == 0 else { return }
        stopAuxiliaryHotkeys()
        setupAllHotkeys()
    }

    func refreshMeetingHotkey() {
        guard suspendCount == 0 else { return }
        meetingHotkeyManager?.stop()
        meetingHotkeyManager = nil
        setupMeetingHotkey()
    }

    func refreshFileTranscriptionHotkey() {
        guard suspendCount == 0 else { return }
        fileTranscriptionHotkeyManager?.stop()
        fileTranscriptionHotkeyManager = nil
        setupFileTranscriptionHotkey()
    }

    func refreshYouTubeTranscriptionHotkey() {
        guard suspendCount == 0 else { return }
        youtubeTranscriptionHotkeyManager?.stop()
        youtubeTranscriptionHotkeyManager = nil
        setupYouTubeTranscriptionHotkey()
    }

    // MARK: - Suspend / Resume

    /// Stand down every global hotkey CGEvent tap while a hotkey recorder UI
    /// is capturing keystrokes. Without this, the head-of-tap chord and
    /// key-code handlers swallow the keyDown the user is trying to record,
    /// silently fire their own actions (e.g. start a meeting recording mid-
    /// Settings), and leave the recorder to commit a wrong modifier-chord on
    /// release. Pair every call with `resume()`.
    func suspend() {
        suspendCount += 1
        if suspendCount == 1 {
            stopAll()
        }
    }

    /// Re-arm every global hotkey CGEvent tap after recording finishes,
    /// reading current values from `settingsViewModel` so a freshly-recorded
    /// trigger comes online immediately.
    func resume() {
        guard suspendCount > 0 else { return }
        suspendCount -= 1
        if suspendCount == 0 {
            setupAllHotkeys()
        }
    }

    func setupAllHotkeys() {
        guard suspendCount == 0 else { return }
        setupDictationHotkeys()
        setupMeetingHotkey()
        setupFileTranscriptionHotkey()
        setupYouTubeTranscriptionHotkey()
    }

    /// Test-only inspection. Exists so the suspend/resume refcount can be
    /// asserted without exposing the storage to production callers.
    var suspendCountForTesting: Int { suspendCount }

    func setDictationHotkeyEntriesForTesting(
        _ entries: [(spec: DictationHotkeyPlan.Spec, manager: HotkeyManager)]
    ) {
        dictationHotkeyEntries = entries
    }

    func stopAll() {
        stopDictationHotkeys()
        stopAuxiliaryHotkeys()
    }

    private func stopAuxiliaryHotkeys() {
        meetingHotkeyManager?.stop()
        fileTranscriptionHotkeyManager?.stop()
        youtubeTranscriptionHotkeyManager?.stop()
        meetingHotkeyManager = nil
        fileTranscriptionHotkeyManager = nil
        youtubeTranscriptionHotkeyManager = nil
    }
}
