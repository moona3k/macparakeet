import Foundation
import Sparkle
import SwiftUI
import AppKit
import MacParakeetCore
import MacParakeetViewModels

enum SettingsDictationHotkeyDisplay {
    static func pushToTalkDisplayLabelOverride(
        pushToTalk: HotkeyTrigger,
        handsFree: HotkeyTrigger
    ) -> String? {
        guard HotkeyTrigger.isSharedDictationGesture(
            handsFree: handsFree,
            pushToTalk: pushToTalk
        ) else {
            return nil
        }
        guard !HotkeyTrigger.isDefaultDictationGesturePreset(
            handsFree: handsFree,
            pushToTalk: pushToTalk
        ) else {
            return nil
        }
        return "Hold \(sharedGestureKeyLabel(for: pushToTalk))"
    }

    static func handsFreeDisplayLabelOverride(
        handsFree: HotkeyTrigger,
        pushToTalk: HotkeyTrigger
    ) -> String? {
        guard HotkeyTrigger.isSharedDictationGesture(
            handsFree: handsFree,
            pushToTalk: pushToTalk
        ) else {
            return nil
        }
        return "Double-tap \(sharedGestureKeyLabel(for: handsFree))"
    }

    static func handsFreeDefaultLabelOverride(
        pushToTalk: HotkeyTrigger
    ) -> String? {
        handsFreeDisplayLabelOverride(
            handsFree: .defaultDictation,
            pushToTalk: pushToTalk
        )
    }

    private static func sharedGestureKeyLabel(for trigger: HotkeyTrigger) -> String {
        switch trigger.kind {
        case .disabled:
            return "Disabled"
        case .modifier:
            if trigger.modifierName == "fn" {
                return "Fn"
            }
            return trigger.shortSymbol
        case .keyCode, .chord, .modifierChord:
            return trigger.shortSymbol
        }
    }
}

private extension SettingsCaptureWorkflow {
    var title: LocalizedStringKey {
        switch self {
        case .dictation: "Dictation"
        case .transcription: "Transcription"
        case .meetings: "Meetings"
        }
    }

    var systemImage: String {
        switch self {
        case .dictation: "waveform"
        case .transcription: "doc.text"
        case .meetings: "record.circle"
        }
    }
}

struct SettingsView: View {
    @Bindable var viewModel: SettingsViewModel
    @Bindable var llmSettingsViewModel: LLMSettingsViewModel
    @Bindable var voiceProfilesViewModel: VoiceProfilesViewModel
    let updater: SPUUpdater
    let transformHotkeys: [Prompt]
    let requestedTab: SettingsTab?
    let requestedAnchor: String?
    let requestedTabRevision: Int
    let onRequestedTabConsumed: () -> Void
    /// Fired by each `HotkeyRecorderView` when it starts/stops capturing
    /// keystrokes. Wired up to `AppHotkeyCoordinator.suspend` / `resume` so
    /// active global taps don't swallow the keyDown the user is recording.
    let onHotkeyRecordingStateChanged: (Bool) -> Void

    @State private var rootViewModel = SettingsRootViewModel()
    @FocusState private var searchFieldFocused: Bool
    /// Set when a search-result row is tapped. Each tab's `ScrollView`
    /// watches this via `.task(id:)`; whichever ScrollView is on screen
    /// when this transitions to a non-nil anchor scrolls itself there
    /// and clears the target. Using `task(id:)` (not `onChange`) so it
    /// fires both on transition AND on initial mount of the destination
    /// tab — important because tapping a result almost always triggers
    /// a tab swap, which mounts a new ScrollView.
    @State private var pendingScrollTarget: String?
    @State private var automaticallyChecksForUpdates: Bool
    @State private var automaticallyDownloadsUpdates: Bool
    @State private var copiedBuildIdentity = false
    /// Which downloaded model a destructive confirmation is pending for. Drives
    /// the shared delete-confirmation alert on the Engine tab.
    @State private var pendingModelDeletion: PendingModelDeletion?
    /// Set when the Cohere tile is tapped before its model is downloaded, so
    /// the Cohere Model card appears and the user can pick a checkpoint
    /// before the first download.
    @State private var cohereModelSetupRequested = false
    @State private var pendingMeetingAudioRetention: PendingMeetingAudioRetention?
    @State private var coherePolicyRelaunchInFlight = false
    @State private var showVoiceProfiles = false
    /// Owned by this view rather than the app: the sheet is the only consumer,
    /// and it reloads from the store each time it opens.
    @State private var advancedTranscriptionExpanded = false

    init(
        viewModel: SettingsViewModel,
        llmSettingsViewModel: LLMSettingsViewModel,
        voiceProfilesViewModel: VoiceProfilesViewModel,
        updater: SPUUpdater,
        transformHotkeys: [Prompt] = [],
        requestedTab: SettingsTab? = nil,
        requestedAnchor: String? = nil,
        requestedTabRevision: Int = 0,
        onRequestedTabConsumed: @escaping () -> Void = {},
        onHotkeyRecordingStateChanged: @escaping (Bool) -> Void
    ) {
        self.viewModel = viewModel
        self.llmSettingsViewModel = llmSettingsViewModel
        self.voiceProfilesViewModel = voiceProfilesViewModel
        self.updater = updater
        self.transformHotkeys = transformHotkeys
        self.requestedTab = requestedTab
        self.requestedAnchor = requestedAnchor
        self.requestedTabRevision = requestedTabRevision
        self.onRequestedTabConsumed = onRequestedTabConsumed
        self.onHotkeyRecordingStateChanged = onHotkeyRecordingStateChanged
        self._rootViewModel = State(initialValue: SettingsRootViewModel(initialTab: requestedTab))
        self._automaticallyChecksForUpdates = State(initialValue: updater.automaticallyChecksForUpdates)
        self._automaticallyDownloadsUpdates = State(initialValue: updater.automaticallyDownloadsUpdates)
    }

    var body: some View {
        VStack(spacing: 0) {
            settingsHeaderShell
                .padding(.horizontal, DesignSystem.Spacing.lg)
                .padding(.top, DesignSystem.Spacing.md)
                .padding(.bottom, DesignSystem.Spacing.sm)

            // The tab bar stays visible during search so the user can
            // bail back to a tab at any time. Search results replace
            // the tab body; pending scroll targets only fire after the
            // user picks a result and the destination tab mounts.
            //
            // The animation crossfades the body when entering/exiting
            // search. Tab-to-tab swaps stay snappy: only `isSearching`
            // is animated, not `activeTab`.
            Group {
                if rootViewModel.isSearching {
                    SettingsSearchResultsList(
                        results: SettingsSearchIndex.matches(
                            rootViewModel.searchQuery,
                            hasEnrolledVoices: voiceProfilesViewModel.hasEnrolledVoices,
                            speakerDetectionEnabled: viewModel.meetingSpeakerDiarization
                        ),
                        onSelect: handleSearchResultTap
                    )
                } else {
                    switch rootViewModel.activeTab {
                    case .capture:
                        captureTabContent
                    case .engine:
                        engineTabContent
                    case .ai:
                        aiTabContent
                    case .system:
                        systemTabContent
                    }
                }
            }
            .animation(DesignSystem.Animation.contentSwap, value: rootViewModel.isSearching)
        }
        .background(DesignSystem.Colors.background)
        .background(focusSearchHotkey)
        .task {
            // Search can open before the Meeting Recording card ever mounts.
            // Its management destination must reflect existing voices then too.
            await voiceProfilesViewModel.load()
        }
        .onAppear {
            viewModel.refreshLaunchAtLoginStatus()
            viewModel.startPermissionPolling()
            viewModel.refreshStats()
            viewModel.refreshEntitlements()
            viewModel.engine.refreshModelStatus()
            viewModel.engine.refreshSpeechEngineSwitchAvailability()
            viewModel.refreshPendingMeetingRecoveries()
        }
        .onDisappear {
            viewModel.stopPermissionPolling()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            viewModel.engine.refreshSpeechEngineSwitchAvailability()
            guard AppFeatures.calendarEnabled,
                rootViewModel.activeTab == .capture,
                displayedCaptureWorkflow == .meetings,
                !rootViewModel.isSearching
            else { return }
            Task {
                await viewModel.refreshCalendarAccess()
                await viewModel.refreshCalendarNotificationAuthorization()
            }
        }
        .onAppear {
            if requestedTab != nil || requestedAnchor != nil {
                openRequestedSettingsDestination(tab: requestedTab, anchor: requestedAnchor)
                onRequestedTabConsumed()
            }
        }
        .onChange(of: requestedTabRevision) { _, _ in
            if requestedTab != nil || requestedAnchor != nil {
                openRequestedSettingsDestination(tab: requestedTab, anchor: requestedAnchor)
                onRequestedTabConsumed()
            }
        }
    }

    // MARK: - Tabbed Shell

    /// Tab badges roll up the worst per-card status the user can act on.
    /// `.ok` / `.info` are intentionally silent on the badges — a
    /// permanent green dot would just be visual debt.
    private var settingsHeaderShell: some View {
        SettingsHeaderLayout {
            SettingsTabBar(
                activeTab: tabBindingExitingSearch,
                tabBadges: tabBadges
            )

            SettingsSearchField(
                query: $rootViewModel.searchQuery,
                isFocused: $searchFieldFocused
            )
            .frame(minWidth: 200, maxWidth: 280)
            .layoutPriority(1)
        }
    }

    /// Per-tab attention badges. Only `.required` and `.recommended`
    /// surface here — they're the two states that mean "the user has
    /// something to do on this tab." `resetCleanupCard`'s `.required
    /// "Destructive"` chip is intentionally excluded: the chip is a
    /// severity *label* on a deliberate destination, not an action item.
    /// Wraps `rootViewModel.activeTab` so that any tab tap during search
    /// also exits search mode. Without this, the body stays gated on
    /// `isSearching` first and the tab pill slides over to the new tab
    /// while the search results remain on screen — the click looks
    /// accepted but nothing useful happens. `clearSearch()` is a no-op
    /// when not searching, so non-search tab taps are unaffected.
    private var tabBindingExitingSearch: Binding<SettingsTab> {
        Binding(
            get: { rootViewModel.activeTab },
            set: { newTab in
                rootViewModel.activeTab = newTab
                rootViewModel.clearSearch()
            }
        )
    }

    private var tabBadges: [SettingsTab: SettingsStatusChip.Status] {
        var badges: [SettingsTab: SettingsStatusChip.Status] = [:]

        var captureStatuses: [SettingsCardStatus?] = [
            viewModel.microphoneGranted
                ? SettingsCardStatus(.ok, label: "Granted")
                : SettingsCardStatus(.required, label: "Permission required")
        ]
        if AppFeatures.meetingRecordingEnabled {
            captureStatuses.append(meetingRecordingCardStatus)
        }
        if let badge = Self.attentionBadge(for: captureStatuses) {
            badges[.capture] = badge
        }

        if let badge = Self.attentionBadge(for: [
            engineSelectorCardStatus,
            enginesModelsCardStatus,
        ]) {
            badges[.engine] = badge
        }

        if let badge = Self.attentionBadge(for: [aiProviderCardStatus]) {
            badges[.ai] = badge
        }

        if let badge = Self.attentionBadge(for: [permissionsCardStatus]) {
            badges[.system] = badge
        }

        return badges
    }

    /// Picks the worst actionable severity from a card-status list, or
    /// returns nil when nothing is actionable (`.ok` / `.info` / no chip
    /// at all). Static so it can't accidentally read view state.
    private static func attentionBadge(for statuses: [SettingsCardStatus?]) -> SettingsStatusChip.Status? {
        let actual = statuses.compactMap { $0?.status }
        if actual.contains(.required) { return .required }
        if actual.contains(.recommended) { return .recommended }
        return nil
    }

    /// Search-result tap handler. Order of operations matters:
    /// 1. Set the scroll target so `task(id:)` on the destination tab's
    ///    ScrollView sees a non-nil value when it mounts.
    /// 2. Switch to the result's tab — this swaps the body away from
    ///    the search results and into the destination tab's ScrollView.
    /// 3. Clear the search query — this also drops `isSearching` to
    ///    false. SwiftUI batches these so the user perceives one swap.
    private func handleSearchResultTap(_ entry: SettingsSearchEntry) {
        if entry.tab == .capture, let section = captureSection(for: entry.cardAnchor) {
            rootViewModel.activeCaptureWorkflow = section
        }
        expandAdvancedTranscriptionIfNeeded(anchor: entry.cardAnchor)
        pendingScrollTarget = normalizedScrollAnchor(for: entry.cardAnchor, tab: entry.tab)
        rootViewModel.activeTab = entry.tab
        rootViewModel.clearSearch()
    }

    private func openRequestedSettingsDestination(tab: SettingsTab?, anchor: String?) {
        let destinationTab = tab ?? rootViewModel.activeTab
        if destinationTab == .capture, let anchor, let section = captureSection(for: anchor) {
            rootViewModel.activeCaptureWorkflow = section
        }
        expandAdvancedTranscriptionIfNeeded(anchor: anchor)
        if let anchor {
            pendingScrollTarget = normalizedScrollAnchor(for: anchor, tab: destinationTab)
        }
        rootViewModel.open(tab: destinationTab)
    }

    private func normalizedScrollAnchor(for anchor: String, tab: SettingsTab) -> String {
        guard tab == .capture, let section = captureSection(for: anchor) else {
            return anchor
        }
        switch section {
        case .dictation:
            return "dictation"
        case .transcription:
            return "transcription"
        case .meetings:
            return "meeting"
        }
    }

    private func expandAdvancedTranscriptionIfNeeded(anchor: String?) {
        if anchor == SettingsSearchIndex.advancedTranscriptionAnchor {
            advancedTranscriptionExpanded = true
        }
    }

    private func captureSection(for anchor: String) -> SettingsCaptureWorkflow? {
        if anchor.hasPrefix("dictation") {
            return .dictation
        }
        if anchor.hasPrefix("transcription") {
            return .transcription
        }
        if anchor.hasPrefix("meeting") {
            return AppFeatures.meetingRecordingEnabled ? .meetings : nil
        }
        return nil
    }

    /// Hidden button that registers ⌘F as a focus shortcut. Lives in a
    /// `.background` so it's not visible but still reachable by the
    /// keyboard-shortcut dispatcher. macOS convention.
    private var focusSearchHotkey: some View {
        Button("Focus Search") {
            searchFieldFocused = true
        }
        .keyboardShortcut("f", modifiers: .command)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    /// Capture tab — daily-ops config for the three product workflows. The
    /// shared microphone strip stays above the workflow picker because input is
    /// a capture prerequisite, not a fourth mode.
    private var captureTabContent: some View {
        scrollableTabBody {
            captureMicrophoneStrip.id("audio.input")
            captureWorkflowSwitcher

            Group {
                switch displayedCaptureWorkflow {
                case .dictation:
                    dictationCard.id("dictation")
                case .transcription:
                    transcriptionCard.id("transcription")
                case .meetings:
                    if AppFeatures.meetingRecordingEnabled {
                        meetingRecordingCard.id("meeting")
                    }
                }
            }
            .animation(DesignSystem.Animation.contentSwap, value: rootViewModel.activeCaptureWorkflow)
        }
    }

    /// Engine tab — speech recognition stack, decomposed into cards so each
    /// surface owns one decision the user makes:
    ///
    /// 1. `engineSelectorCard` — primary engine plus an Advanced disclosure
    ///    for the optional recordings/files override
    /// 2. `engineParakeetModelCard` — which Parakeet build? (Parakeet only —
    ///    multilingual `v3`, English-only `v2`, or Unified)
    /// 3. `engineNemotronModelCard` — which Nemotron build? (Nemotron only —
    ///    multilingual vs English-only)
    /// 4. `engineCohereVariantCard` — which Cohere checkpoint? (Cohere only,
    ///    or after a Cohere tile tap before any download), then
    ///    `engineCohereModelCard` — GPU vs Neural Engine? (Cohere only)
    /// 5. `engineLanguageCard` — which language? (Whisper only in Settings)
    /// 6. `enginesModelsCard` — what's the local model state?
    ///
    /// Cards 2–5 appear for engines used by either route, so model/language
    /// controls stay available when live speech and recordings differ.
    private var engineTabContent: some View {
        scrollableTabBody {
            engineSelectorCard.id("engine.selector")
            engineParakeetModelCard.id("engine.parakeetModel")
            engineNemotronModelCard.id("engine.nemotronModel")
            engineCohereVariantCard.id("engine.cohereVariant")
            engineCohereModelCard.id("engine.cohereModel")
            engineLanguageCard.id("engine.language")
            enginesModelsCard.id("engine.models")
        }
        .alert(
            modelDeletionAlertTitle,
            isPresented: Binding(
                get: { pendingModelDeletion != nil },
                set: { if !$0 { pendingModelDeletion = nil } }
            ),
            presenting: pendingModelDeletion
        ) { deletion in
            Button("Cancel", role: .cancel) { pendingModelDeletion = nil }
            Button("Delete", role: .destructive) { performModelDeletion(deletion) }
        } message: { deletion in
            Text(modelDeletionMessage(for: deletion))
        }
        .alert(
            speechEngineSwitchConfirmationTitle,
            isPresented: Binding(
                get: { viewModel.engine.pendingSpeechEngineSwitchConfirmation != nil },
                set: { if !$0 { viewModel.engine.cancelPendingSpeechEngineSwitchConfirmation() } }
            ),
            presenting: viewModel.engine.pendingSpeechEngineSwitchConfirmation
        ) { engine in
            Button("Cancel", role: .cancel) {
                viewModel.engine.cancelPendingSpeechEngineSwitchConfirmation()
            }
            Button("Switch to \(engine.displayName)") {
                withAnimation(DesignSystem.Animation.contentSwap) {
                    viewModel.engine.confirmPendingSpeechEngineSwitch()
                }
            }
        } message: { engine in
            Text(speechEngineSwitchConfirmationMessage(for: engine))
        }
    }

    /// A downloaded model awaiting delete confirmation. `parakeet` and
    /// `nemotron` carry the specific build; Whisper deletion follows the
    /// configured Whisper variant from `EngineSettingsViewModel.deleteWhisperModel()`,
    /// so the alert copy stays variant-agnostic here.
    private enum PendingModelDeletion: Identifiable, Equatable {
        case parakeet(ParakeetModelVariant)
        case nemotron(NemotronModelVariant)
        case whisper
        case cohere(CohereModelVariant)

        var id: String {
            switch self {
            case .parakeet(let variant): "parakeet-\(variant.rawValue)"
            case .nemotron(let variant): "nemotron-\(variant.rawValue)"
            case .whisper: "whisper"
            case .cohere(let variant): "cohere-\(variant.rawValue)"
            }
        }
    }

    private struct PendingMeetingAudioRetention: Identifiable, Equatable {
        let retention: MeetingAudioRetention

        var id: String { retention.configurationValue }
    }

    private func modelLifecycle(for key: SpeechEngineVariantKey) -> SpeechEngineModelLifecycle {
        SpeechEngineCapabilityRegistry.capabilities(for: key).modelLifecycle
    }

    private func parakeetModelLifecycle(for variant: ParakeetModelVariant) -> SpeechEngineModelLifecycle {
        modelLifecycle(for: .parakeet(variant))
    }

    private func nemotronModelLifecycle(for variant: NemotronModelVariant) -> SpeechEngineModelLifecycle {
        modelLifecycle(for: .nemotron(variant))
    }

    private func nemotronUsesFixedLanguage(_ variant: NemotronModelVariant) -> Bool {
        SpeechEngineCapabilityRegistry.capabilities(for: .nemotron(variant))
            .supportedLanguages.mode == .fixed
    }

    private var whisperModelLifecycle: SpeechEngineModelLifecycle {
        modelLifecycle(for: .whisper(viewModel.engine.whisperModelVariant))
    }

    private var cohereModelLifecycle: SpeechEngineModelLifecycle {
        cohereModelLifecycle(for: viewModel.engine.cohereModelVariant)
    }

    private func cohereModelLifecycle(for variant: CohereModelVariant) -> SpeechEngineModelLifecycle {
        modelLifecycle(for: .cohere(variant))
    }

    private func approximateDownloadSize(
        for lifecycle: SpeechEngineModelLifecycle,
        fallback: String
    ) -> String {
        lifecycle.approximateDownloadSize ?? fallback
    }

    private func sentenceDownloadSize(
        for lifecycle: SpeechEngineModelLifecycle,
        fallback: String
    ) -> String {
        guard let size = lifecycle.approximateDownloadSize else {
            return fallback
        }
        if size.hasPrefix("~") {
            return "about \(size.dropFirst())"
        }
        return size
    }

    private func sentenceStartDownloadSize(
        for lifecycle: SpeechEngineModelLifecycle,
        fallback: String
    ) -> String {
        let size = sentenceDownloadSize(for: lifecycle, fallback: fallback)
        guard let first = size.first else { return size }
        return first.uppercased() + String(size.dropFirst())
    }

    /// Names the model in the alert title; falls back to a generic title once
    /// the alert is dismissed and `pendingModelDeletion` is nil.
    private var modelDeletionAlertTitle: String {
        switch pendingModelDeletion {
        case .parakeet(let variant): "Delete \(parakeetModelLifecycle(for: variant).modelName)?"
        case .nemotron(let variant): "Delete \(nemotronModelLifecycle(for: variant).modelName)?"
        case .whisper: "Delete the Whisper model?"
        case .cohere(let variant): "Delete \(cohereModelLifecycle(for: variant).modelName)?"
        case nil: "Delete this model?"
        }
    }

    private func modelDeletionMessage(for deletion: PendingModelDeletion) -> String {
        switch deletion {
        case .parakeet(let variant):
            let lifecycle = parakeetModelLifecycle(for: variant)
            let size = approximateDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
            return "This frees \(size). You can download \(lifecycle.modelName) again at any time."
        case .nemotron(let variant):
            let lifecycle = nemotronModelLifecycle(for: variant)
            let size = approximateDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
            return "This frees \(size). You can download \(lifecycle.modelName) again at any time."
        case .whisper:
            return "This removes the configured Whisper model download from this Mac. You can download it again at any time."
        case .cohere(let variant):
            let lifecycle = cohereModelLifecycle(for: variant)
            let size = sentenceDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
            return "This frees \(size). You can download \(lifecycle.modelName) again at any time."
        }
    }

    private func performModelDeletion(_ deletion: PendingModelDeletion) {
        pendingModelDeletion = nil
        Task { @MainActor in
            let availability = await viewModel.engine.refreshSpeechEngineSwitchAvailabilityNow()
            guard availability == .available else {
                viewModel.engine.speechEngineError =
                    EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability)
                return
            }
            switch deletion {
            case .parakeet(let variant):
                viewModel.engine.deleteParakeetVariant(variant)
            case .nemotron(let variant):
                viewModel.engine.deleteNemotronVariant(variant)
            case .whisper:
                viewModel.engine.deleteWhisperModel()
            case .cohere(let variant):
                viewModel.engine.deleteCohereVariant(variant)
            }
        }
    }

    private var speechEngineSwitchConfirmationTitle: String {
        guard let engine = viewModel.engine.pendingSpeechEngineSwitchConfirmation else {
            return "Switch speech engine?"
        }
        return "Switch to \(engine.displayName)?"
    }

    private func speechEngineSwitchConfirmationMessage(for engine: SpeechEnginePreference) -> String {
        switch engine {
        case .nemotron:
            return "Nemotron is a Beta streaming engine. It can improve live preview responsiveness, but quality varies by language and audio. Dictation, file transcription, and meetings pause until the switch finishes."
        case .whisper:
            if viewModel.engine.whisperHasBeenOptimized {
                return "Whisper may take a moment to load. Dictation, file transcription, and meetings pause until the switch finishes."
            }
            return "Preparing Whisper can take several minutes the first time while Core ML optimizes it for this Mac. Dictation, file transcription, and meetings pause until the switch finishes."
        case .parakeet:
            return "Switching back to Parakeet reloads the speech engine. Dictation, file transcription, and meetings pause until the switch finishes."
        case .cohere:
            let output = viewModel.engine.cohereModelVariant.providesWordTimestamps
                ? "with word timestamps and speaker labels but no live preview or auto language detection"
                : "with no live preview, word timestamps, speaker labels, or auto language detection"
            return "\(viewModel.engine.cohereModelVariant.modelName) is a local batch engine. It records first and transcribes after you stop, \(output). Dictation, file transcription, and meetings pause until the switch finishes."
        }
    }

    /// AI tab — optional setup for summaries, chat, prompt actions, and Ask.
    /// The card body owns the guided local/API/CLI paths. The tab badge stays
    /// quiet unless a real connection test fails; AI is opt-in and should not
    /// create speculative warnings.
    private var aiTabContent: some View {
        scrollableTabBody {
            aiProviderCard.id("ai.provider")
        }
    }

    /// System tab — everything that isn't daily-ops, ordered by frequency of
    /// use. The destructive `resetCleanupCard` lives at the very bottom and
    /// fences itself with a red trash icon, a red "Destructive" chip, and a
    /// per-action confirmation alert — no extra pre-card divider needed.
    private var systemTabContent: some View {
        scrollableTabBody {
            appearanceCard.id("system.appearance")
            startupCard.id("system.startup")
            permissionsCard.id("system.permissions")
            storageCard.id("system.storage")
            updatesCard.id("system.updates")
            privacyCard.id("system.privacy")
            onboardingCard.id("system.onboarding")
            aboutCard.id("system.about")
            resetCleanupCard.id("system.reset")
        }
        .alert(
            "Remove meeting audio automatically?",
            isPresented: Binding(
                get: { pendingMeetingAudioRetention != nil },
                set: { if !$0 { pendingMeetingAudioRetention = nil } }
            ),
            presenting: pendingMeetingAudioRetention
        ) { pending in
            Button("Cancel", role: .cancel) { pendingMeetingAudioRetention = nil }
            Button("Enable Auto-Removal", role: .destructive) {
                viewModel.confirmMeetingAudioRetentionChange(pending.retention)
                pendingMeetingAudioRetention = nil
            }
        } message: { pending in
            Text(meetingAudioRetentionConfirmationMessage(for: pending.retention))
        }
    }

    /// Common scaffold for all four tab bodies: ScrollView wrapped in a
    /// `ScrollViewReader`, with a `.task(id: pendingScrollTarget)` that
    /// scrolls to a search-result anchor when the parent sets one.
    ///
    /// Using `task(id:)` (not `onChange`) means we react both to in-tab
    /// transitions AND to the destination tab's freshly-mounted ScrollView
    /// — important because tapping a search result usually triggers a
    /// tab swap, mounting a new ScrollView that needs to scroll to a
    /// target the parent set just before the swap.
    @ViewBuilder
    private func scrollableTabBody<Content: View>(
        @ViewBuilder _ cards: @escaping () -> Content
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                    cards()
                }
                .padding(DesignSystem.Spacing.lg)
            }
            .task(id: pendingScrollTarget) {
                guard let target = pendingScrollTarget else { return }
                // Tiny delay so the destination ScrollView has had a
                // layout pass before we ask it to scroll. Without this,
                // scrollTo on a freshly-mounted ScrollView is a no-op
                // because the target id isn't registered yet.
                try? await Task.sleep(nanoseconds: 50_000_000)
                withAnimation(DesignSystem.Animation.contentSwap) {
                    proxy.scrollTo(target, anchor: .top)
                }
                pendingScrollTarget = nil
            }
        }
    }

    // MARK: - Appearance

    private var appearanceCard: some View {
        settingsCard(
            title: "Appearance",
            subtitle: "Choose how MacParakeet looks across app windows.",
            icon: "circle.lefthalf.filled"
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                SettingsRow(
                    title: "Theme",
                    detail: viewModel.appAppearanceMode.detail
                ) {
                    Picker("Theme", selection: $viewModel.appAppearanceMode) {
                        ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 260)
                    .accessibilityHint("Choose whether MacParakeet follows macOS or uses a fixed light or dark appearance.")
                }

                Divider()

                settingsToggleRow(
                    title: "Show Discover in the sidebar",
                    detail: "When off, the Discover card is hidden and its feed is not requested.",
                    isOn: $viewModel.showDiscover
                )
            }
        }
    }

    // MARK: - Capture

    private var availableCaptureSections: [SettingsCaptureWorkflow] {
        SettingsCaptureWorkflow.allCases.filter { section in
            section != .meetings || AppFeatures.meetingRecordingEnabled
        }
    }

    private var displayedCaptureWorkflow: SettingsCaptureWorkflow {
        if availableCaptureSections.contains(rootViewModel.activeCaptureWorkflow) {
            return rootViewModel.activeCaptureWorkflow
        }
        return .dictation
    }

    private var captureMicrophoneStrip: some View {
        VStack(spacing: DesignSystem.Spacing.md) {
            SettingsMicrophoneHeader(
                microphoneGranted: viewModel.microphoneGranted,
                statusText: viewModel.selectedMicrophoneStatusText
            ) {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    if !viewModel.microphoneGranted {
                        microphonePermissionActionButton
                    }

                    Picker("Microphone", selection: $viewModel.selectedMicrophoneDeviceUID) {
                        Text("System Default").tag(SettingsViewModel.systemDefaultMicrophoneSelection)
                        ForEach(viewModel.microphoneDeviceOptions) { device in
                            Text(device.displayName).tag(device.uid)
                                .disabled(!device.isAvailable)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160, idealWidth: 220, maxWidth: 280)

                    Button {
                        viewModel.refreshMicrophoneDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .parakeetAction(.secondary)
                    .help("Refresh microphones")
                    .accessibilityLabel("Refresh microphones")
                }
            }

            Divider()

            HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    microphoneLevelMeter(level: viewModel.microphoneTestLevel)
                    Text(microphoneTestTitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(microphoneTestDetailColor)
                        .lineLimit(1)
                        .frame(minWidth: 82, alignment: .leading)
                }

                Spacer()

                Button {
                    switch viewModel.microphoneTestState {
                    case .testing:
                        viewModel.cancelMicrophoneTest()
                    default:
                        viewModel.testSelectedMicrophone()
                    }
                } label: {
                    Label(
                        viewModel.microphoneTestState == .testing ? "Stop" : "Test Input",
                        systemImage: viewModel.microphoneTestState == .testing ? "stop.fill" : "waveform"
                    )
                }
                .parakeetAction(.primaryProminent)
                .disabled(!viewModel.microphoneGranted && viewModel.microphoneTestState != .testing)
                .help(microphoneTestDetail)
            }
        }
        .padding(.horizontal, DesignSystem.Spacing.lg)
        .padding(.vertical, DesignSystem.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
                .fill(DesignSystem.Colors.cardBackground)
                .cardShadow(DesignSystem.Shadows.cardRest)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
                .strokeBorder(DesignSystem.Colors.border.opacity(0.6), lineWidth: 0.5)
        )
    }

    private var captureWorkflowSwitcher: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Text("Capture workflow")
                .font(DesignSystem.Typography.caption.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(.secondary)

            HStack(spacing: DesignSystem.Spacing.sm) {
                ForEach(availableCaptureSections) { section in
                    captureWorkflowButton(section)
                }
            }
        }
        .id("capture.workflow")
    }

    private func captureWorkflowButton(_ section: SettingsCaptureWorkflow) -> some View {
        let isActive = section == displayedCaptureWorkflow
        return Button {
            rootViewModel.activeCaptureWorkflow = section
        } label: {
            HStack(spacing: DesignSystem.Spacing.sm) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isActive ? DesignSystem.Colors.accent : DesignSystem.Colors.textTertiary)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)

                Text(section.title)
                    .font(DesignSystem.Typography.body.weight(.semibold))
                    .foregroundStyle(isActive ? DesignSystem.Colors.textPrimary : DesignSystem.Colors.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                    .fill(isActive ? DesignSystem.Colors.accentLight : DesignSystem.Colors.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                    .strokeBorder(
                        isActive ? DesignSystem.Colors.accent.opacity(0.75) : DesignSystem.Colors.border.opacity(0.55),
                        lineWidth: isActive ? 1 : 0.5
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title)
        .accessibilityHint("Shows settings for this capture workflow")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - Microphone Helpers

    private var microphoneTestTitle: String {
        switch viewModel.microphoneTestState {
        case .idle:
            return "Input test"
        case .testing:
            return "Listening..."
        case .succeeded:
            return "Input detected"
        case .failed:
            return "Input test failed"
        }
    }

    private var microphoneTestDetail: String {
        switch viewModel.microphoneTestState {
        case .idle:
            return viewModel.microphoneGranted
                ? "Run a short level check before recording."
                : viewModel.microphoneStatus == .notDetermined
                    ? "Grant microphone access to test input. File transcription does not need it."
                    : "Open System Settings → Privacy & Security → Microphone, then try again."
        case .testing:
            return "Speak into the selected microphone."
        case .succeeded:
            return "This microphone is producing audio."
        case .failed(let message):
            return message
        }
    }

    private var microphoneTestDetailColor: Color {
        switch viewModel.microphoneTestState {
        case .failed:
            return DesignSystem.Colors.errorRed
        default:
            return .secondary
        }
    }

    private func microphoneLevelMeter(level: Float) -> some View {
        GeometryReader { proxy in
            let clamped = CGFloat(max(0, min(1, level)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DesignSystem.Colors.surfaceElevated)
                Capsule()
                    .fill(DesignSystem.Colors.accent)
                    .frame(width: max(6, proxy.size.width * clamped))
                    .animation(.easeOut(duration: 0.12), value: clamped)
            }
        }
        .frame(width: 96, height: 8)
        .accessibilityLabel("Microphone input level")
        .accessibilityValue("\(Int(max(0, min(1, level)) * 100)) percent")
    }

    // MARK: - Startup

    /// OS-integration card in System tab. Renamed from the legacy
    /// `generalCard` and stripped of "Show idle pill" (which moved to the
    /// Dictation card during the IA refactor — the idle pill is a
    /// dictation-UX choice, not OS chrome).
    private var startupCard: some View {
        settingsCard(
            title: "Startup",
            subtitle: "How MacParakeet starts and where it appears on your Mac.",
            icon: "power"
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                settingsToggleRow(
                    title: "Launch at login",
                    detail: "Start MacParakeet automatically when you sign in.",
                    isOn: $viewModel.launchAtLogin
                )

                if !viewModel.launchAtLoginDetail.isEmpty || viewModel.launchAtLoginError != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        if !viewModel.launchAtLoginDetail.isEmpty {
                            Text(viewModel.launchAtLoginDetail)
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let error = viewModel.launchAtLoginError {
                            Text(error)
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(DesignSystem.Colors.errorRed)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()

                settingsToggleRow(
                    title: "Hide menu bar icon",
                    detail: "Remove MacParakeet from the menu bar. The Dock icon stays available.",
                    isOn: Binding(
                        get: { !viewModel.showMenuBarIcon },
                        set: { viewModel.setMenuBarIconHidden($0) }
                    )
                )

                Divider()

                settingsToggleRow(
                    title: "Menu bar only mode",
                    detail: "Hide the Dock icon and run from the menu bar only.",
                    isOn: Binding(
                        get: { viewModel.menuBarOnlyMode },
                        set: { viewModel.setMenuBarOnlyMode($0) }
                    )
                )
            }
        }
    }

    // MARK: - Dictation

    private var liveDictationPreviewDetail: String {
        if viewModel.engine.speechEnginePreference == .cohere {
            return "Cohere is batch-only, so preview stays off until transcription finishes."
        }

        return "Shows a running transcript above the dictation pill as you speak. Parakeet and Nemotron support preview; Whisper shows text only when you finish."
    }

    private var dictationCard: some View {
        settingsCard(
            title: "Dictation",
            subtitle: "Global shortcuts and silence behavior.",
            icon: "waveform"
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                HStack(alignment: .center) {
                    rowText(
                        title: "Push to talk",
                        detail: "Hold to dictate, release to stop."
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    VStack(alignment: .trailing, spacing: 4) {
                        HotkeyRecorderView(
                            trigger: $viewModel.pushToTalkHotkeyTrigger,
                            defaultTrigger: .defaultPushToTalk,
                            displayLabelOverride: pushToTalkHotkeyDisplayLabelOverride,
                            additionalValidation: { candidate in
                                pushToTalkHotkeyValidation(for: candidate)
                            },
                            onRecordingStateChanged: onHotkeyRecordingStateChanged
                        )

                        if let conflict = pushToTalkHotkeyConflictMessage(for: viewModel.pushToTalkHotkeyTrigger) {
                            hotkeyConflictText(conflict)
                        }
                    }
                }

                Divider()

                HStack(alignment: .center) {
                    rowText(
                        title: "Hands-free mode",
                        detail: handsFreeHotkeyDetail
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    VStack(alignment: .trailing, spacing: 4) {
                        HotkeyRecorderView(
                            trigger: $viewModel.hotkeyTrigger,
                            defaultTrigger: .defaultDictation,
                            displayLabelOverride: handsFreeHotkeyDisplayLabelOverride,
                            defaultLabelOverride: handsFreeHotkeyDefaultLabelOverride,
                            additionalValidation: { candidate in
                                dictationHotkeyValidation(for: candidate)
                            },
                            onRecordingStateChanged: onHotkeyRecordingStateChanged
                        )

                        if let conflict = dictationHotkeyConflictMessage(for: viewModel.hotkeyTrigger) {
                            hotkeyConflictText(conflict)
                        }
                    }
                }

                Divider()

                DisclosureGroup {
                    VStack(spacing: DesignSystem.Spacing.md) {
                        Text("Both shortcuts stay active, so you can switch keyboards without changing settings.")
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        transcriptionHotkeyRow(
                            title: "Push to talk",
                            detail: "Hold to dictate, release to stop.",
                            surface: .alternatePushToTalk,
                            trigger: $viewModel.alternatePushToTalkHotkeyTrigger
                        )
                        Divider()
                        transcriptionHotkeyRow(
                            title: "Hands-free mode",
                            detail: HotkeyTrigger.isSharedDictationGesture(
                                handsFree: viewModel.alternateHandsFreeHotkeyTrigger,
                                pushToTalk: viewModel.alternatePushToTalkHotkeyTrigger
                            )
                                ? "Double-tap to start; tap a configured hands-free shortcut to stop."
                                : "Tap to start; tap a configured hands-free shortcut to stop.",
                            surface: .alternateHandsFree,
                            trigger: $viewModel.alternateHandsFreeHotkeyTrigger
                        )
                    }
                    .padding(.top, DesignSystem.Spacing.sm)
                } label: {
                    rowText(title: "Additional shortcuts", detail: additionalShortcutsDetail)
                }

                Divider()

                transcriptionHotkeyRow(
                    title: "AI-polished dictation",
                    detail: aiPolishHotkeyDetail,
                    surface: .dictationAIPolish,
                    trigger: $viewModel.dictationAIPolishHotkeyTrigger,
                    setupAction: llmSettingsViewModel.isAIFormatterAvailable
                        ? nil
                        : ("Set up AI", { openRequestedSettingsDestination(tab: .ai, anchor: "ai.provider") })
                )

                if !viewModel.hotkeyTrigger.isDisabled
                    || !viewModel.pushToTalkHotkeyTrigger.isDisabled
                    || !viewModel.dictationAIPolishHotkeyTrigger.isDisabled
                {
                    Divider()

                    dictationModeGuide
                }

                Divider()

                // Relocated from the legacy `generalCard` during the IA
                // refactor. The idle pill *is* the dictation summon button,
                // so it belongs alongside the dictation hotkey, not in the
                // OS-integration startup section.
                settingsToggleRow(
                    title: "Show dictation pill at all times",
                    detail: "When off, the pill hides until you use a dictation shortcut.",
                    isOn: $viewModel.showIdlePill
                )

                Divider()

                HStack(alignment: .center) {
                    rowText(
                        title: "Pill position",
                        detail: "Screen edge for the dictation pill and live preview."
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    Picker("Pill position", selection: $viewModel.dictationOverlayPlacement) {
                        ForEach(DictationOverlayPlacement.allCases, id: \.self) { placement in
                            Text(placement.displayTitle).tag(placement)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                Divider()

                settingsToggleRow(
                    title: "Live transcript preview",
                    detail: liveDictationPreviewDetail,
                    isBeta: true,
                    // Animate via the binding so only this toggle's state change
                    // animates the sub-row reveal/reflow — not a blanket
                    // container animation that could catch unrelated controls.
                    isOn: $viewModel.showLiveDictationPreview.animation(.easeInOut(duration: 0.2))
                )

                if viewModel.showLiveDictationPreview {
                    Divider()
                    HStack(alignment: .center) {
                        rowText(
                            title: "Preview text size",
                            detail: "Text size for the live transcript preview."
                        )
                        Spacer(minLength: DesignSystem.Spacing.md)
                        Picker("Preview text size", selection: $viewModel.dictationPreviewTextSize) {
                            ForEach(DictationPreviewTextSize.allCases, id: \.self) { size in
                                Text(size.displayTitle).tag(size)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }

                Divider()
                HStack(alignment: .center) {
                    rowText(
                        title: "Undo window",
                        detail: "How long cancel waits before discarding a dictation."
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    Picker("Undo window", selection: $viewModel.dictationUndoCountdown) {
                        ForEach(DictationUndoCountdown.allCases, id: \.self) { countdown in
                            Text(countdown.displayTitle).tag(countdown)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                Divider()

                settingsToggleRow(
                    title: "Escape cancels dictation",
                    detail: "Press Escape to cancel a dictation in progress. Turn this off if another app needs Escape while you dictate.",
                    isOn: $viewModel.escapeCancelsDictation
                )

                Divider()

                settingsToggleRow(
                    title: "Preserve discarded dictations",
                    detail: "Keeps canceled dictations in History instead of deleting them. They are never pasted. Needs Save dictation history; audio is kept only when Save audio recordings is on.",
                    isOn: $viewModel.preserveDiscardedDictations
                )

                Divider()

                settingsToggleRow(
                    title: "Auto-stop after silence",
                    detail: "Stops recording when speech pauses for the selected delay.",
                    isOn: $viewModel.silenceAutoStop
                )

                if viewModel.silenceAutoStop {
                    Divider()
                    HStack(alignment: .center) {
                        rowText(
                            title: "Silence delay",
                            detail: "How long silence must persist before dictation stops."
                        )
                        Spacer(minLength: DesignSystem.Spacing.md)
                        Picker("Silence delay", selection: $viewModel.silenceDelay) {
                            Text("1 sec").tag(1.0)
                            Text("1.5 sec").tag(1.5)
                            Text("2 sec").tag(2.0)
                            Text("3 sec").tag(3.0)
                            Text("5 sec").tag(5.0)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 140)
                    }
                }

                Divider()

                settingsToggleRow(
                    title: "Instant dictation",
                    detail: "Keeps the mic ready so dictation starts faster and catches your first words. macOS shows the mic indicator while this is on. Paused for Bluetooth mics such as AirPods to protect playback quality.",
                    isBeta: true,
                    isOn: $viewModel.instantDictationEnabled
                )

                Divider()

                settingsToggleRow(
                    title: "Pause media while dictating",
                    detail: "Pauses playing media while you dictate and resumes it when you stop. On speakers, a moment of audio can reach the mic before the pause takes effect; headphones avoid this.",
                    isBeta: true,
                    isOn: $viewModel.pauseMediaDuringDictation
                )

                Divider()

                settingsToggleRow(
                    title: "Play sounds when dictation starts and stops",
                    detail: "Plays a short cue when the mic opens and another when it closes, so you know when to speak. Follows the macOS sound effects setting. On speakers, the mic can pick up the cues; use headphones to keep them out of saved audio.",
                    isOn: Binding(
                        get: { viewModel.playDictationCaptureSounds },
                        set: { isOn in
                            viewModel.playDictationCaptureSounds = isOn
                            if isOn { SoundManager.shared.play(.recordStart) }
                        }
                    )
                )

                Divider()

                if viewModel.playDictationCaptureSounds {
                    DictationSoundSettingsSection(controller: SoundManager.shared.dictationSounds)
                    Divider()
                }

                settingsToggleRow(
                    title: "Allow dictation control from links",
                    detail: "Let links start, stop, or toggle dictation. Any app or website can send these links while enabled. Only enable this for automations you trust.",
                    isOn: $viewModel.dictationURLControlEnabled
                )

                Divider()

                settingsToggleRow(
                    title: "Keep dictation on clipboard",
                    detail: "Leaves a copy of the pasted text on the clipboard, which helps when a remote desktop needs a manual ⌘V.",
                    isOn: $viewModel.keepDictationOnClipboard
                )

                Divider()

                settingsToggleRow(
                    title: "Streaming cursor",
                    detail: "Types the finished transcript into the app instead of pasting it all at once. Multi-line results still paste, and so does everything when Reduce Motion is on. Undo (⌘Z) may remove typed text in several steps.",
                    isOn: $viewModel.dictationStreamingCursorEnabled
                )
            }
        }
    }

    // MARK: - Transcription

    private var meetingRecordingCard: some View {
        SettingsCard(
            title: "Meeting Recording",
            subtitle: "Dedicated controls for meeting audio capture.",
            icon: "record.circle",
            status: meetingRecordingCardStatus
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                HStack(alignment: .center) {
                    rowText(
                        title: "Meeting hotkey",
                        detail: "Global shortcut that immediately starts or stops meeting recording."
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    VStack(alignment: .trailing, spacing: 4) {
                        HotkeyRecorderView(
                            trigger: $viewModel.meetingHotkeyTrigger,
                            defaultTrigger: .defaultMeetingRecording,
                            additionalValidation: { candidate in
                                meetingHotkeyValidation(for: candidate)
                            },
                            onRecordingStateChanged: onHotkeyRecordingStateChanged
                        )

                        if let conflict = meetingHotkeyConflictMessage(for: viewModel.meetingHotkeyTrigger) {
                            hotkeyConflictText(conflict)
                        }
                    }
                }

                Divider()

                settingsToggleRow(
                    title: "Show floating meeting controls",
                    detail: "Shows the small recording pill while a meeting is active. Turn this off to control recording from the menu bar, hotkey, or Meetings tab.",
                    isOn: $viewModel.showMeetingRecordingPill
                )

                Divider()

                settingsToggleRow(
                    title: "Open app when meeting ends",
                    detail: "Brings MacParakeet forward showing the transcript when a recording finishes. Turn this off to keep working — the meeting saves to your library in the background.",
                    isOn: $viewModel.openAppAfterMeetingEnd
                )

                Divider()

                settingsToggleRow(
                    title: "Notify when transcript is ready",
                    detail: "Plays a chime and shows a notification when a meeting finishes transcribing in the background. Applies only when Open app when meeting ends is off.",
                    isOn: $viewModel.notifyOnMeetingEnd
                )
                .disabled(viewModel.openAppAfterMeetingEnd)

                Divider()

                HStack(alignment: .center) {
                    rowText(
                        title: "Audio sources",
                        detail: viewModel.meetingAudioSourceMode.detail
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    Picker("Audio sources", selection: $viewModel.meetingAudioSourceMode) {
                        ForEach(MeetingAudioSourceMode.allCases, id: \.self) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)
                }

                Divider()

                settingsToggleRow(
                    title: "Allow recording control from links",
                    detail: "Let links start, stop, pause, or resume meetings. Any app or website can send these links while enabled. Only enable this for automations you trust.",
                    isOn: $viewModel.meetingURLControlEnabled
                )

                Divider()

                settingsToggleRow(
                    title: "Start meetings muted",
                    detail: "Begin recording with your microphone off. Unmute from the meeting panel when you want to speak. System-audio-only capture ignores this. Changes apply to your next recording.",
                    isOn: $viewModel.startMeetingsMuted
                )
                .disabled(!viewModel.meetingAudioSourceMode.capturesMicrophone)

                Divider()

                settingsToggleRow(
                    title: "Live transcription during recording",
                    detail: "Show a transcript as you record. Turn off to reduce processing during meetings; "
                        + "the full transcript is still created after you stop. Changes apply to your next recording.",
                    isOn: $viewModel.meetingLiveTranscriptionEnabled
                )

                Divider()

                settingsToggleRow(
                    title: "Speaker detection",
                    detail: AppFeatures.isVoiceProfilesAvailable()
                        ? "Split captured system audio into other speakers after recording when audio is clear."
                        : "Automatically label up to eight other speakers in system audio after recording. "
                            + "Your microphone stays labeled Me.",
                    isOn: $viewModel.meetingSpeakerDiarization
                )

                // The toggle is gated twice over — the feature must be
                // available, and speaker detection on, since without clusters
                // there is nothing to remember.
                if AppFeatures.isVoiceProfilesAvailable(), viewModel.meetingSpeakerDiarization {
                    rememberSpeakersRow
                }

                // The management row answers to the flag *or* to voices being
                // stored. A build where the flag is off can still be sitting on
                // voices enrolled while it was on — a DEBUG session with
                // `--enable-voice-profiles`, then a normal launch — and
                // biometric data with no way to delete it is the one outcome
                // this feature must never produce. Someone with neither sees no
                // administration row for a feature they do not have.
                if AppFeatures.isVoiceProfilesAvailable()
                    || voiceProfilesViewModel.hasEnrolledVoices
                {
                    voiceProfilesManagementRow
                }

                Divider()

                settingsToggleRow(
                    title: "Also save meetings to a folder",
                    detail: "MacParakeet always keeps the complete meeting in its library. Turn this on to also save a copy, in the format you choose, to a folder.",
                    isOn: $viewModel.meetingAutoSave
                )

                if viewModel.meetingAutoSave {
                    meetingAutoSaveOptionsView
                }

                // Recording reminders, calendar start, and activity stop share
                // a subsection. Each feature flag independently exposes it.
                if AppFeatures.calendarEnabled || AppFeatures.meetingAutoStopEnabled
                    || AppFeatures.meetingActivityDetectionEnabled
                {
                    Divider()

                    meetingAutomationSection
                }

                if viewModel.pendingMeetingRecoveryCount > 0 {
                    Divider()

                    HStack(alignment: .center) {
                        rowText(
                            title: "Pending recovery",
                            detail: "\(viewModel.pendingMeetingRecoveryCount) partial recording\(viewModel.pendingMeetingRecoveryCount == 1 ? "" : "s")"
                        )
                        Spacer(minLength: DesignSystem.Spacing.md)
                        Button {
                            viewModel.requestPendingMeetingRecovery()
                        } label: {
                            Label("Recover", systemImage: "arrow.clockwise")
                        }
                        .parakeetAction(.secondary)
                    }
                }
            }
        }
    }

    /// Header status chip for the Meeting Recording card. Surfaces the
    /// screen-recording-permission state only when the selected meeting source
    /// mode captures system audio.
    private var meetingRecordingCardStatus: SettingsCardStatus? {
        SettingsStatusRules.meetingRecordingCardStatus(
            meetingRecordingEnabled: AppFeatures.meetingRecordingEnabled,
            screenRecordingGranted: viewModel.screenRecordingGranted,
            meetingAudioSourceMode: viewModel.meetingAudioSourceMode
        )
    }

    /// Independent meeting reminders and automation controls: prompt-only
    /// activity detection (ADR-024), calendar start (ADR-017), and activity
    /// stop (ADR-023). Any enabled feature flag renders this subsection.
    private var meetingAutomationSection: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("Reminders and automation")
                    .font(DesignSystem.Typography.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if AppFeatures.meetingActivityDetectionEnabled {
                settingsToggleRow(
                    title: "Remind me to record meetings",
                    detail:
                        "Offers to record calls in supported meeting apps and Google Meet, Zoom, or Teams browser tabs. Browser detection uses Accessibility access. Recording starts only when you choose Record.",
                    isBeta: true,
                    isOn: Binding(
                        get: { viewModel.meetingActivityDetectionMode != .off },
                        set: { viewModel.meetingActivityDetectionMode = $0 ? .prompt : .off }
                    )
                )
            }

            if AppFeatures.calendarEnabled {
                if AppFeatures.meetingActivityDetectionEnabled { Divider() }
                CalendarSettingsView(viewModel: viewModel)
            }

            if AppFeatures.meetingAutoStopEnabled {
                if AppFeatures.calendarEnabled || AppFeatures.meetingActivityDetectionEnabled {
                    Divider()
                }

                settingsToggleRow(
                    title: "Stop recording automatically",
                    detail: "Stops when the meeting app quits, or when both your microphone and system audio stay quiet for a few minutes. A countdown lets you keep recording.",
                    isBeta: true,
                    isOn: $viewModel.meetingAutoStopEnabled
                )
            }
        }
    }

    /// The switch reports intent rather than owning the value: turning it on
    /// has to pass through consent, so the view model decides whether the
    /// preference actually moves.
    private var rememberSpeakersRow: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Divider()

            settingsToggleRow(
                title: "Remember speakers",
                detail: "Suggest a name in later meetings once you have named someone. Suggestions always need your confirmation, and voice samples never leave this Mac.",
                isBeta: true,
                isOn: Binding(
                    get: { viewModel.rememberSpeakers },
                    set: { viewModel.requestRememberSpeakers($0) }
                )
            )

            if viewModel.rememberSpeakers, let acknowledgedAt = viewModel.voiceprintConsentAcknowledgedAt {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    Text("Permission confirmed \(acknowledgedAt.formatted(date: .abbreviated, time: .shortened)).")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Withdraw") { viewModel.withdrawVoiceprintConsent() }
                        .parakeetAction(.secondary)
                }
            }

        }
        .sheet(isPresented: $viewModel.isRequestingVoiceprintConsent) {
            VoiceProfileConsentSheet(viewModel: viewModel)
        }
    }

    /// Outside every preference check. Voices stored before the user turned
    /// anything off are still on disk, and this is the only screen that can
    /// show or remove one of them.
    private var voiceProfilesManagementRow: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Divider()

            HStack(spacing: DesignSystem.Spacing.sm) {
                rowText(
                    title: "Voice profiles",
                    detail: "See and delete the voices saved on this Mac."
                )
                Spacer(minLength: DesignSystem.Spacing.md)
                Button("Manage…") { showVoiceProfiles = true }
                    .parakeetAction(.secondary)
            }
        }
        // Cleared on dismissal: the view model is shared with the Reset &
        // Cleanup card, so a rename failure raised inside the sheet would
        // otherwise reappear under "Delete data", attributed to a destructive
        // action the user never took.
        .sheet(isPresented: $showVoiceProfiles, onDismiss: { voiceProfilesViewModel.clearError() }) {
            VoiceProfilesSheet(viewModel: voiceProfilesViewModel)
        }
    }

    private var meetingAutoSaveOptionsView: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            Text("Each complete meeting, including its transcript, notes, details, AI results, and any saved audio, stays in \(meetingArtifactsDisplayPath). After each meeting, a copy in the selected format is also saved to the folder below.")
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            autoSaveOptions(
                format: $viewModel.meetingAutoSaveFormat,
                folderPath: viewModel.meetingAutoSaveFolderPath,
                formatDetail: "File format also saved to the selected folder.",
                panelMessage: "Select a folder for auto-saved meetings",
                resetHelp: "Reset to the default folder (~/Documents/MacParakeet/Meetings)",
                warning: viewModel.meetingAutoSaveFolderWarning,
                onChooseFolder: { url in
                    Task { await viewModel.chooseMeetingAutoSaveFolder(url: url) }
                },
                onResetFolder: {
                    Task { await viewModel.resetMeetingAutoSaveFolder() }
                }
            )

            if viewModel.meetingAutoSaveFormat == .txt || viewModel.meetingAutoSaveFormat == .md {
                VStack(spacing: DesignSystem.Spacing.sm) {
                    settingsToggleRow(
                        title: "Include timestamps",
                        detail: "Add one timestamp at the start of each reading paragraph.",
                        isOn: $viewModel.meetingAutoSaveIncludeTimestamps
                    )

                    Divider()

                    settingsToggleRow(
                        title: "Include speaker labels",
                        detail: "Show speaker names when meeting speaker information is available.",
                        isOn: $viewModel.meetingAutoSaveIncludeSpeakerLabels
                    )

                    Divider()

                    settingsToggleRow(
                        title: "Include meeting details",
                        detail: "Add the title, duration, and other available transcript details.",
                        isOn: $viewModel.meetingAutoSaveIncludeMetadata
                    )
                }
                .padding(DesignSystem.Spacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                        .fill(DesignSystem.Colors.surfaceElevated)
                )
            }
        }
        .task {
            await viewModel.refreshMeetingAutoSaveFolderStatus()
        }
    }

    private var meetingArtifactsDisplayPath: String {
        (AppPaths.meetingRecordingsDir as NSString).abbreviatingWithTildeInPath
    }

    private var transcriptionCard: some View {
        settingsCard(
            title: "Transcription",
            subtitle: "Options for file and video URL transcription.",
            icon: "doc.text"
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                transcriptionHotkeyRow(
                    title: "File transcription hotkey",
                    detail: "Opens the file picker from anywhere on macOS.",
                    surface: .fileTranscription,
                    trigger: $viewModel.fileTranscriptionHotkeyTrigger
                )

                Divider()

                transcriptionHotkeyRow(
                    title: "Video URL transcription hotkey",
                    detail: "Opens the video URL panel from anywhere on macOS.",
                    surface: .youtubeTranscription,
                    trigger: $viewModel.youtubeTranscriptionHotkeyTrigger
                )

                Divider()

                HStack(alignment: .center) {
                    rowText(
                        title: "Video download audio quality",
                        detail: viewModel.youtubeAudioQuality.detail
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    Picker("Video download audio quality", selection: $viewModel.youtubeAudioQuality) {
                        ForEach(YouTubeAudioQuality.allCases, id: \.self) { quality in
                            Text(quality.displayTitle).tag(quality)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(minWidth: 170, idealWidth: 210, maxWidth: 260)
                }

                Divider()

                settingsToggleRow(
                    title: "Speaker detection",
                    detail: AppFeatures.isVoiceProfilesAvailable()
                        ? "Add speaker labels to file and URL transcriptions when audio is clear."
                        : "Automatically label up to eight speakers in file and URL transcriptions.",
                    isOn: $viewModel.speakerDiarization
                )

                Divider()

                settingsToggleRow(
                    title: "Notify when transcription finishes",
                    detail: "Plays a sound when a file, URL, or batch transcription finishes, and shows a notification when MacParakeet is in the background.",
                    isOn: $viewModel.notifyOnTranscriptionComplete
                )

                Divider()

                settingsToggleRow(
                    title: "Auto-save transcripts to disk",
                    detail: "Automatically write a file to the chosen folder after every transcription completes.",
                    isOn: $viewModel.autoSaveTranscripts
                )

                if viewModel.autoSaveTranscripts {
                    autoSaveOptionsView
                }
            }
        }
    }

    /// A transcription-hotkey row with a recorder and an inline conflict
    /// warning when the trigger collides with dictation, meeting, or the
    /// other transcription hotkey. Default trigger is `.disabled` — users opt
    /// in by recording a key.
    private var hotkeyConflictSnapshot: HotkeyConflictPolicy.SettingsSnapshot {
        HotkeyConflictPolicy.SettingsSnapshot(
            handsFree: viewModel.hotkeyTrigger,
            pushToTalk: viewModel.pushToTalkHotkeyTrigger,
            meeting: viewModel.meetingHotkeyTrigger,
            fileTranscription: viewModel.fileTranscriptionHotkeyTrigger,
            youtubeTranscription: viewModel.youtubeTranscriptionHotkeyTrigger,
            dictationAIPolish: viewModel.dictationAIPolishHotkeyTrigger,
            alternateHandsFree: viewModel.alternateHandsFreeHotkeyTrigger,
            alternatePushToTalk: viewModel.alternatePushToTalkHotkeyTrigger,
            transformHotkeys: transformHotkeys,
            meetingRecordingEnabled: AppFeatures.meetingRecordingEnabled
        )
    }

    /// The AI polish shortcut still dictates without a saved AI provider, but
    /// formatting is skipped, so the row states which case applies.
    private var aiPolishHotkeyDetail: String {
        llmSettingsViewModel.isAIFormatterAvailable
            ? "Tap to start and stop. Formats this dictation with AI before pasting, even when AI formatting for dictation is off."
            : "Needs an AI provider to format your dictation. Until one is set up, this shortcut pastes plain, unformatted text."
    }

    private func transcriptionHotkeyRow(
        title: String,
        detail: String,
        surface: HotkeyConflictPolicy.Surface,
        trigger: Binding<HotkeyTrigger>,
        setupAction: (title: String, action: () -> Void)? = nil
    ) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                rowText(title: title, detail: detail)
                if let setupAction {
                    Button(setupAction.title, action: setupAction.action)
                        .parakeetAction(.subtle)
                        .font(DesignSystem.Typography.caption)
                }
            }
            Spacer(minLength: DesignSystem.Spacing.md)
            VStack(alignment: .trailing, spacing: 4) {
                HotkeyRecorderView(
                    trigger: trigger,
                    defaultTrigger: .disabled,
                    additionalValidation: { candidate in
                        HotkeyConflictPolicy.settingsValidation(
                            candidate: candidate,
                            surface: surface,
                            snapshot: hotkeyConflictSnapshot
                        )
                    },
                    onRecordingStateChanged: onHotkeyRecordingStateChanged
                )

                if let conflict = conflictMessage(trigger: trigger.wrappedValue, surface: surface) {
                    transcriptionHotkeyConflictText(conflict)
                }
            }
        }
    }

    private func conflictMessage(
        trigger: HotkeyTrigger,
        surface: HotkeyConflictPolicy.Surface
    ) -> String? {
        HotkeyConflictPolicy.settingsConflictMessage(
            for: trigger,
            surface: surface,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func dictationHotkeyValidation(for candidate: HotkeyTrigger) -> HotkeyTrigger.ValidationResult {
        HotkeyConflictPolicy.settingsValidation(
            candidate: candidate,
            surface: .handsFreeDictation,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func pushToTalkHotkeyValidation(for candidate: HotkeyTrigger) -> HotkeyTrigger.ValidationResult {
        HotkeyConflictPolicy.settingsValidation(
            candidate: candidate,
            surface: .pushToTalk,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func meetingHotkeyValidation(for candidate: HotkeyTrigger) -> HotkeyTrigger.ValidationResult {
        HotkeyConflictPolicy.settingsValidation(
            candidate: candidate,
            surface: .meetingRecording,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func dictationHotkeyConflictMessage(for trigger: HotkeyTrigger) -> String? {
        HotkeyConflictPolicy.settingsConflictMessage(
            for: trigger,
            surface: .handsFreeDictation,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func pushToTalkHotkeyConflictMessage(for trigger: HotkeyTrigger) -> String? {
        HotkeyConflictPolicy.settingsConflictMessage(
            for: trigger,
            surface: .pushToTalk,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func meetingHotkeyConflictMessage(for trigger: HotkeyTrigger) -> String? {
        HotkeyConflictPolicy.settingsConflictMessage(
            for: trigger,
            surface: .meetingRecording,
            snapshot: hotkeyConflictSnapshot
        )
    }

    private func transcriptionHotkeyConflictText(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10))
            Text(message)
                .font(DesignSystem.Typography.micro)
        }
        .foregroundStyle(DesignSystem.Colors.errorRed)
    }

    private func hotkeyConflictText(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10))
            Text(message)
                .font(DesignSystem.Typography.micro)
        }
        .foregroundStyle(DesignSystem.Colors.errorRed)
    }

    private var autoSaveOptionsView: some View {
        autoSaveOptions(
            format: $viewModel.autoSaveFormat,
            folderPath: viewModel.autoSaveFolderPath,
            formatDetail: "File format for saved transcripts.",
            panelMessage: "Select a folder for auto-saved transcripts",
            resetHelp: "Reset to the default folder (~/Documents/MacParakeet/Transcriptions)",
            onChooseFolder: { viewModel.chooseAutoSaveFolder(url: $0) },
            onResetFolder: { viewModel.resetAutoSaveFolder() }
        )
    }

    private func autoSaveOptions(
        format: Binding<AutoSaveFormat>,
        folderPath: String?,
        formatDetail: String,
        panelMessage: String,
        resetHelp: String,
        warning: String? = nil,
        onChooseFolder: @escaping (URL) -> Void,
        onResetFolder: @escaping () -> Void
    ) -> some View {
        VStack(spacing: DesignSystem.Spacing.sm) {
            HStack {
                rowText(title: "Format", detail: formatDetail)
                Spacer(minLength: DesignSystem.Spacing.md)
                Picker("", selection: format) {
                    ForEach(AutoSaveFormat.allCases, id: \.self) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Folder")
                        .font(DesignSystem.Typography.body)
                    if let path = folderPath {
                        Text(path)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("No folder selected")
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: DesignSystem.Spacing.md)
                Button("Reset") { onResetFolder() }
                    .parakeetAction(.secondary)
                    .help(resetHelp)
                Button("Choose…") {
                    if let url = Self.presentAutoSaveFolderPicker(message: panelMessage) {
                        onChooseFolder(url)
                    }
                }
                .parakeetAction(.secondary)
            }

            if let warning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignSystem.Colors.warningAmber)
                        .padding(.top, 1)
                    Text(warning)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(DesignSystem.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.surfaceElevated)
        )
    }

    /// Open the system folder picker. Returns the chosen URL or `nil` if the
    /// user cancelled. Used by the "Choose…" button in the auto-save options row.
    static func presentAutoSaveFolderPicker(message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: - AI Provider

    private var aiProviderCard: some View {
        SettingsCard(
            title: "AI Setup",
            subtitle: "Optional. Powers summaries, chat, meeting Ask, and Transforms.",
            icon: "brain",
            status: aiProviderCardStatus
        ) {
            LLMSettingsView(viewModel: llmSettingsViewModel)
        }
    }

    /// Reflect the same saved-versus-draft status as the AI settings body.
    /// AI remains opt-in, so a missing configuration is never required.
    private var aiProviderCardStatus: SettingsCardStatus? {
        switch llmSettingsViewModel.setupStatus {
        case .cannotConnect:
            return SettingsCardStatus(.recommended, label: "Last test failed")
        case .ready:
            return SettingsCardStatus(.ok, label: "Ready")
        case .setUpNeeded:
            return nil
        }
    }

    // MARK: - Storage

    /// Storage card is read-only stats + retention toggles. Destructive
    /// operations moved to `resetCleanupCard` so the configuration surface
    /// can stay scrollable without exposing a wipe button to a misclick.
    private var storageCard: some View {
        SettingsCard(
            title: "Storage",
            subtitle: "Retention preferences and current disk usage.",
            icon: "internaldrive"
        ) {
            VStack(spacing: DesignSystem.Spacing.md) {
                settingsToggleRow(
                    title: "Save dictation history",
                    detail: "When off, dictations are still pasted but not saved to History. Voice stats are still counted.",
                    isOn: $viewModel.saveDictationHistory
                )

                Divider()

                settingsToggleRow(
                    title: "Save audio recordings",
                    detail:
                        "Keeps each dictation's audio in History. A dictation that fails to transcribe "
                        + "always keeps its recording so you can retry.",
                    isOn: $viewModel.saveAudioRecordings
                )

                Divider()

                settingsToggleRow(
                    title: "Keep downloaded video audio",
                    detail: "Turn off to auto-delete downloaded audio after transcription.",
                    isOn: $viewModel.saveTranscriptionAudio
                )

                Divider()

                meetingAudioRetentionRow

                Divider()

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 190), spacing: DesignSystem.Spacing.md)],
                    spacing: DesignSystem.Spacing.md
                ) {
                    metricTile(
                        title: "Dictation Records",
                        value: "\(viewModel.dictationCount)",
                        detail: viewModel.dictationCount == 1 ? "entry" : "entries"
                    )

                    metricTile(
                        title: "Video Downloads",
                        value: "\(viewModel.youtubeDownloadCount)",
                        detail: viewModel.formattedYouTubeStorage
                    )

                    metricTile(
                        title: "Meeting Audio",
                        value: "\(viewModel.meetingAudioRecordingCount)",
                        detail: viewModel.formattedMeetingAudioStorage
                    )
                }
            }
        }
    }

    private var meetingAudioRetentionRow: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
                rowText(
                    title: "Meeting audio retention",
                    detail: "Choose how long MacParakeet keeps meeting audio after the transcript is saved."
                )
                Spacer(minLength: DesignSystem.Spacing.md)
                Picker("Meeting audio retention", selection: meetingAudioRetentionModeBinding) {
                    ForEach(MeetingAudioRetentionMode.allCases) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 250)
            }

            if viewModel.meetingAudioRetention.mode == .deleteAfterDays {
                HStack(spacing: DesignSystem.Spacing.sm) {
                    Text("Delete after")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.secondary)
                    TextField("30", value: meetingAudioRetentionDaysBinding, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 64)
                    Stepper(
                        "Meeting audio retention days",
                        value: meetingAudioRetentionDaysBinding,
                        in: MeetingAudioRetention.deleteAfterDaysRange
                    )
                    .labelsHidden()
                    Text(viewModel.meetingAudioRetention.deleteAfterDays == 1 ? "day" : "days")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.secondary)
                    Text("1-365")
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Text("Transcripts stay. Removed audio is deleted permanently, so those meetings can no longer be played back, retranscribed, or analyzed for speakers.")
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var meetingAudioRetentionModeBinding: Binding<MeetingAudioRetentionMode> {
        Binding(
            get: { viewModel.meetingAudioRetention.mode },
            set: { mode in
                requestMeetingAudioRetentionChange(
                    MeetingAudioRetention.make(
                        mode: mode,
                        days: viewModel.savedMeetingAudioRetentionDays
                    )
                )
            }
        )
    }

    private var meetingAudioRetentionDaysBinding: Binding<Int> {
        Binding(
            get: { viewModel.meetingAudioRetention.deleteAfterDays },
            set: { days in
                requestMeetingAudioRetentionChange(.deleteAfterDays(clampedMeetingAudioRetentionDays(days)))
            }
        )
    }

    private func clampedMeetingAudioRetentionDays(_ days: Int) -> Int {
        min(
            max(days, MeetingAudioRetention.minDeleteAfterDays),
            MeetingAudioRetention.maxDeleteAfterDays
        )
    }

    private func requestMeetingAudioRetentionChange(_ retention: MeetingAudioRetention) {
        guard viewModel.requiresMeetingAudioRetentionConfirmation(for: retention) else {
            viewModel.setMeetingAudioRetention(retention)
            return
        }
        pendingMeetingAudioRetention = PendingMeetingAudioRetention(retention: retention)
    }

    private func meetingAudioRetentionConfirmationMessage(for retention: MeetingAudioRetention) -> String {
        switch retention {
        case .keepForever:
            return ""
        case .deleteAfterDays(let days):
            return "MacParakeet will remove saved meeting audio older than \(MeetingAudioRetention.normalizedDeleteAfterDays(days)) days. Transcripts, notes, AI results, and chats stay, but those meetings can no longer be played back, retranscribed, or analyzed for speakers."
        case .deleteImmediately:
            return "New meetings will not keep audio once their transcript is saved. Audio from past meetings is kept. Transcripts, notes, AI results, and chats stay, but new meetings can no longer be played back, retranscribed, or analyzed for speakers."
        }
    }

    // MARK: - Reset & Cleanup

    /// Holds every destructive operation in the app. Lives at the bottom of
    /// the System tab; the red trash icon, red "Destructive" chip, and
    /// per-action confirmation alert do all the fencing — no inner panel,
    /// no pre-card divider, no double "Reset & Cleanup" labeling.
    ///
    /// Body is two semantically labeled subgroups (Delete data vs Reset
    /// counters), each containing one or more rows. Every row follows the
    /// standard Settings rhythm: title + per-action detail on the left,
    /// destructive button on the right — the same shape as
    /// `SettingsToggleRow` so the eye doesn't have to relearn this card.
    private var resetCleanupCard: some View {
        SettingsCard(
            title: "Reset & Cleanup",
            subtitle: "Permanent. These cannot be undone.",
            icon: "trash",
            iconTint: DesignSystem.Colors.errorRed,
            status: SettingsCardStatus(.required, label: "Destructive")
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                resetSection(
                    label: "Delete data",
                    caption: "Deletes saved items. Your lifetime stats stay."
                ) {
                    if let error = viewModel.storageCleanupError {
                        Text(error)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.errorRed)
                    }

                    // The voice-profile row below deletes through its own view
                    // model, so its failures land in a different property and
                    // would otherwise be invisible on this card.
                    if let error = voiceProfilesViewModel.errorMessage {
                        Text(error)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.errorRed)
                    }

                    resetActionRow(
                        title: "Dictation history",
                        detail: "All dictations and their audio files.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Clear…",
                            accessibilityLabel: "Clear all dictations",
                            confirmationTitle: "Clear All Dictations?",
                            confirmationMessage: "This will delete all \(viewModel.dictationCount) dictation\(viewModel.dictationCount == 1 ? "" : "s"), their audio files, and any hidden entries kept only for stats. Your lifetime stats are not affected. This cannot be undone.",
                            confirmButtonLabel: "Clear All",
                            perform: viewModel.clearAllDictations
                        )
                    )

                    Divider()

                    resetActionRow(
                        title: "Transform history",
                        detail: "Saved Transform runs only. Transform definitions and shortcuts stay.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Clear…",
                            accessibilityLabel: "Clear Transform history",
                            confirmationTitle: "Clear Transform History?",
                            confirmationMessage: "This will delete all saved Transform runs. Transform definitions and shortcuts are not affected. This cannot be undone.",
                            confirmButtonLabel: "Clear History",
                            perform: viewModel.clearTransformHistory
                        )
                    )

                    Divider()

                    resetActionRow(
                        title: "Downloaded video audio",
                        detail: "Saved audio files only. Transcriptions stay; audio detaches.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Clear…",
                            accessibilityLabel: "Clear downloaded video audio",
                            confirmationTitle: "Clear Downloaded Video Audio?",
                            confirmationMessage: "This will delete all downloaded video audio files and detach them from existing transcriptions. This cannot be undone.",
                            confirmButtonLabel: "Clear Audio",
                            perform: viewModel.clearDownloadedYouTubeAudio
                        )
                    )

                    // In Reset & Cleanup as well as inside the feature block:
                    // this is where people look for "delete my data", and it
                    // has to be findable without knowing where voices come
                    // from. Not gated on the feature flag either: a build with
                    // it off can still hold voices enrolled while it was on.
                    Divider()

                    resetActionRow(
                        title: "Voice profiles",
                        detail: "Saved voices and any still waiting to be named. Names already applied to transcripts stay.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Forget…",
                            accessibilityLabel: "Forget all voice profiles",
                            confirmationTitle: "Forget All Voices?",
                            confirmationMessage: "This deletes every saved voice, its samples, and any voices still waiting to be named. Names already applied to your transcripts stay as they are. This cannot be undone.",
                            confirmButtonLabel: "Forget All",
                            perform: { Task { await voiceProfilesViewModel.forgetAll() } }
                        )
                    )

                    Divider()

                    resetActionRow(
                        title: "Meeting audio",
                        detail: viewModel.isMeetingRecordingActive
                            ? "Stop the active meeting recording before clearing audio."
                            : "Saved meeting audio only. Transcripts stay; audio detaches.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Clear…",
                            accessibilityLabel: "Clear meeting audio",
                            confirmationTitle: "Clear Meeting Audio?",
                            confirmationMessage: "This will delete all saved meeting audio, including interrupted recovery recordings, and detach audio from existing meeting transcripts. Meeting transcripts stay. Any meeting that hasn't been transcribed yet will lose its retry source permanently. This cannot be undone.",
                            confirmButtonLabel: "Clear Audio",
                            perform: viewModel.clearMeetingAudio
                        )
                    )
                    .disabled(viewModel.isMeetingRecordingActive)
                }

                resetSection(
                    label: "Reset counters",
                    caption: "Zeros your lifetime stats. Your dictation history stays."
                ) {
                    resetActionRow(
                        title: "Lifetime voice stats",
                        detail: "Total words, time, count, and longest dictation.",
                        action: ResetDestructiveAction(
                            buttonTitle: "Reset…",
                            accessibilityLabel: "Reset lifetime voice stats",
                            confirmationTitle: "Reset Lifetime Stats?",
                            confirmationMessage: "This will zero your total words, time, count, and longest dictation. Your dictation history is not affected. This cannot be undone.",
                            confirmButtonLabel: "Reset",
                            perform: viewModel.resetLifetimeStats
                        )
                    )
                }
            }
        }
    }

    /// One destructive subgroup — small section header above a list of
    /// action rows. The header uses uppercase tracked caption styling so
    /// the eye reads it as "section label," not "title": same trick the
    /// rest of the app uses for thin section dividers.
    @ViewBuilder
    private func resetSection<Content: View>(
        label: String,
        caption: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(DesignSystem.Typography.caption.weight(.semibold))
                    .textCase(.uppercase)
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Text(caption)
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(.tertiary)
            }

            VStack(spacing: DesignSystem.Spacing.sm) {
                content()
            }
        }
    }

    /// One destructive action — title + detail on the left, button on the
    /// right. Mirrors `SettingsToggleRow` so the destructive card has the
    /// same row rhythm as the rest of Settings.
    private func resetActionRow(
        title: String,
        detail: String,
        action: ResetDestructiveAction
    ) -> some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
            rowText(title: title, detail: detail)
            Spacer(minLength: DesignSystem.Spacing.md)
            SettingsDestructiveButton(
                title: action.buttonTitle,
                accessibilityLabel: action.accessibilityLabel,
                confirmationTitle: action.confirmationTitle,
                confirmationMessage: action.confirmationMessage,
                confirmButtonLabel: action.confirmButtonLabel,
                action: action.perform
            )
        }
    }

    private struct ResetDestructiveAction {
        let buttonTitle: String
        let accessibilityLabel: String
        let confirmationTitle: String
        let confirmationMessage: String
        let confirmButtonLabel: String
        let perform: () -> Void
    }

    // MARK: - Engine

    private var engineSelectorCard: some View {
        SettingsCard(
            title: "Speech Engine",
            subtitle: speechEngineCardSubtitle,
            icon: "cpu",
            status: engineSelectorCardStatus
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                if let banner = speechEngineSwitchBannerState {
                    speechEngineSwitchBanner(title: banner.title, detail: banner.detail)
                }

                engineOptionGrid

                if let banner = nemotronDownloadBannerState {
                    EngineDownloadBanner(
                        title: nemotronUsesFixedLanguage(viewModel.engine.nemotronModelVariant)
                            ? "Nemotron Speech EN Beta"
                            : "Nemotron 3.5 Beta",
                        subtitle: banner.subtitle,
                        mode: banner.mode,
                        action: { viewModel.engine.downloadNemotronModel() }
                    )
                }

                if let banner = whisperDownloadBannerState {
                    EngineDownloadBanner(
                        title: "Whisper Large v3 Turbo",
                        subtitle: banner.subtitle,
                        mode: banner.mode,
                        action: { viewModel.engine.downloadWhisperModel() }
                    )
                }

                if let banner = cohereDownloadBannerState {
                    EngineDownloadBanner(
                        title: cohereModelLifecycle.modelName,
                        subtitle: banner.subtitle,
                        mode: banner.mode,
                        action: { viewModel.engine.downloadCohereModel() }
                    )
                }

                if let error = viewModel.engine.speechEngineError {
                    Text(error)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.errorRed)
                }

                Divider()

                advancedTranscriptionDisclosure
                    .id(SettingsSearchIndex.advancedTranscriptionAnchor)
            }
        }
    }

    private var speechEngineCardSubtitle: String {
        if viewModel.engine.usesDifferentFinalTranscriptionEngine {
            return "\(viewModel.engine.speechEnginePreference.displayName) handles dictation and live preview · \(viewModel.engine.transcriptionSpeechEnginePreference.displayName) handles recordings and files."
        }
        return "Your selected engine handles dictation, meetings, recordings, and files."
    }

    private var engineOptionGrid: some View {
        LazyVGrid(columns: engineOptionColumns, alignment: .leading, spacing: DesignSystem.Spacing.md) {
            parakeetEngineTile
            nemotronEngineTile
            whisperEngineTile
            if AppFeatures.cohereEngineEnabled {
                cohereEngineTile
            }
        }
    }

    private var parakeetEngineTile: some View {
        EngineOptionTile(
            icon: "bolt.fill",
            name: "Parakeet",
            tagline: "Everyday local default",
            strengths: [
                "Fast everyday dictation",
                "Timestamps for saved dictations",
                "English + supported European languages",
            ],
            helpText: "Choose Parakeet for fast everyday dictation in supported languages. Use Whisper when your dictation language is outside Parakeet's coverage.",
            modelStatus: displayedParakeetModelStatus,
            isSelected: viewModel.engine.speechEnginePreference == .parakeet,
            isBusy: viewModel.engine.speechEngineSwitching,
            unavailableReason: engineSwitchUnavailableReason(for: .parakeet),
            selectionRole: engineSelectionRole(for: .parakeet),
            onSelect: { selectEngine(.parakeet) }
        )
    }

    private var nemotronEngineTile: some View {
        EngineOptionTile(
            icon: "sparkles",
            name: "Nemotron",
            tagline: "Beta live preview",
            strengths: [
                "Live preview while you speak",
                "English or multilingual builds",
                "Quality varies by language and audio",
            ],
            helpText: "Choose Nemotron when responsive live preview matters more than proven final quality. It is Beta, so validate it on your language, device, and audio.",
            modelStatus: displayedNemotronModelStatus,
            isSelected: viewModel.engine.speechEnginePreference == .nemotron,
            isBusy: viewModel.engine.speechEngineSwitching,
            unavailableReason: engineSwitchUnavailableReason(for: .nemotron),
            selectionRole: engineSelectionRole(for: .nemotron),
            onSelect: { handleNemotronTileTap() }
        )
    }

    private var whisperEngineTile: some View {
        EngineOptionTile(
            icon: "globe",
            name: "Whisper",
            tagline: "Broad-language dictation",
            strengths: [
                "Recorded dictation in many languages",
                "Meeting preview with word timestamps",
                "Slower cold starts; no dictation preview",
            ],
            helpText: "Choose Whisper for recorded dictation outside Parakeet or Nemotron language coverage. It runs locally with word timestamps and can preview meetings, but first use can be slow and live dictation preview stays off.",
            modelStatus: displayedWhisperModelStatus,
            isSelected: viewModel.engine.speechEnginePreference == .whisper,
            isBusy: viewModel.engine.speechEngineSwitching,
            unavailableReason: engineSwitchUnavailableReason(for: .whisper),
            needsFirstOptimize: displayedWhisperModelStatus == .notLoaded
                && !viewModel.engine.whisperHasBeenOptimized,
            selectionRole: engineSelectionRole(for: .whisper),
            onSelect: { handleWhisperTileTap() }
        )
    }

    private var cohereEngineTile: some View {
        EngineOptionTile(
            icon: "waveform",
            name: "Cohere",
            tagline: "Local batch transcripts",
            strengths: [
                "Local record-then-transcribe",
                "Word timestamps on 2.0 models",
                "No dictation or meeting preview",
            ],
            helpText: "Choose Cohere when a local batch transcript is enough and you can set the language. The 2.0 models add word timestamps and speaker labels; 03-2026 is plain text. None has live preview or auto language detection.",
            modelStatus: displayedCohereModelStatus,
            isSelected: viewModel.engine.speechEnginePreference == .cohere,
            isBusy: viewModel.engine.speechEngineSwitching,
            unavailableReason: engineSwitchUnavailableReason(for: .cohere),
            selectionRole: engineSelectionRole(for: .cohere),
            onSelect: { handleCohereTileTap() }
        )
    }

    private var advancedTranscriptionDisclosure: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            DisclosureGroup(isExpanded: $advancedTranscriptionExpanded) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text(
                        "MacParakeet uses your selected speech engine for everything by default. "
                            + "You can choose another engine for completed meeting recordings, files, media, and URLs—for example, for higher accuracy or broader language support when a longer wait is okay."
                    )
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .frame(maxWidth: 900, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
                        Text("Recordings & files")
                            .font(DesignSystem.Typography.body.weight(.medium))
                            .foregroundStyle(DesignSystem.Colors.textPrimary)

                        Spacer(minLength: DesignSystem.Spacing.md)

                        Picker(
                            "Recordings & files engine",
                            selection: Binding(
                                get: { viewModel.engine.recordingsSpeechEngineSelection },
                                set: { viewModel.engine.recordingsSpeechEngineSelection = $0 }
                            )
                        ) {
                            Text("Same as \(viewModel.engine.speechEnginePreference.displayName)")
                                .tag(SpeechEnginePreference?.none)
                            ForEach(transcriptionEngineOptions, id: \.self) { engine in
                                Text(engine.displayName).tag(Optional(engine))
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .tint(DesignSystem.Colors.accent)
                        .frame(minWidth: 190, idealWidth: 210, maxWidth: 240)
                        .disabled(viewModel.engine.speechEngineSwitching)
                        .accessibilityLabel("Engine for recordings and files")
                        .accessibilityHint(
                            "Use the selected speech engine or choose a separate engine for completed meeting recordings, files, media, and URLs."
                        )
                    }

                    Text(recordingsEngineHint)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, DesignSystem.Spacing.sm)
            } label: {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    Text("Advanced transcription")
                        .font(DesignSystem.Typography.body.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.textPrimary)
                    Text(advancedTranscriptionSummary)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
            }
            .tint(DesignSystem.Colors.accent)

            if let error = viewModel.engine.transcriptionSpeechEngineError {
                Text(error)
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(DesignSystem.Colors.errorRed)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var advancedTranscriptionSummary: String {
        if viewModel.engine.usesDifferentFinalTranscriptionEngine {
            return "Recordings & files use \(viewModel.engine.transcriptionSpeechEnginePreference.displayName)."
        }
        return "Optionally use a different engine for recordings & files."
    }

    private var recordingsEngineHint: String {
        if viewModel.engine.usesDifferentFinalTranscriptionEngine {
            return "Dictation and live preview stay on \(viewModel.engine.speechEnginePreference.displayName)."
        }
        return "Using \(viewModel.engine.speechEnginePreference.displayName) for all speech recognition."
    }

    private func engineSelectionRole(
        for engine: SpeechEnginePreference
    ) -> EngineOptionTile.SelectionRole? {
        guard viewModel.engine.usesDifferentFinalTranscriptionEngine,
              viewModel.engine.speechEnginePreference != viewModel.engine.transcriptionSpeechEnginePreference
        else { return nil }
        if viewModel.engine.speechEnginePreference == engine { return .live }
        if viewModel.engine.transcriptionSpeechEnginePreference == engine { return .recordings }
        return nil
    }

    private func engineModelSubtitle(
        _ base: String,
        for engine: SpeechEnginePreference
    ) -> String {
        guard viewModel.engine.usesDifferentFinalTranscriptionEngine,
              viewModel.engine.speechEnginePreference != viewModel.engine.transcriptionSpeechEnginePreference
        else { return base }
        if viewModel.engine.speechEnginePreference == engine {
            return "\(base)\nUsed for live speech."
        }
        if viewModel.engine.transcriptionSpeechEnginePreference == engine {
            return "\(base)\nUsed for recordings & files."
        }
        return base
    }

    private var transcriptionEngineOptions: [SpeechEnginePreference] {
        SpeechEnginePreference.allCases.filter { engine in
            engine != .cohere
                || AppFeatures.cohereEngineEnabled
                || viewModel.engine.transcriptionSpeechEnginePreference == .cohere
        }
    }

    private var engineOptionColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 260), spacing: DesignSystem.Spacing.md, alignment: .top)]
    }

    /// Parakeet build picker (multilingual `v3`, English-only `v2`, and the
    /// English-only Unified build, plus the optional Orukeet preview). Only shown when Parakeet is the active
    /// engine — symmetric to the Whisper Language card. English-only builds fix
    /// the v3 auto-detect mis-firing English as another language (issues #311,
    /// #398); Unified is the punctuated English streaming build (issue #520).
    @ViewBuilder
    private var engineParakeetModelCard: some View {
        if viewModel.engine.usesSpeechEngine(.parakeet) {
            SettingsCard(
                title: "Parakeet Model",
                subtitle: engineModelSubtitle(
                    "Pick what Parakeet optimizes for: supported-language coverage, English timestamps, or readable English live preview.",
                    for: .parakeet
                ),
                icon: "character.book.closed"
            ) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    parakeetModelOptionRow(.v3)
                    Divider()
                    parakeetModelOptionRow(.v2)
                    Divider()
                    parakeetModelOptionRow(.unified)
                    Divider()
                    parakeetModelOptionRow(.orukeet)
                }
            }
            .transition(.opacity)
        }
    }

    private func parakeetModelOptionRow(_ variant: ParakeetModelVariant) -> some View {
        let isSelected = viewModel.engine.parakeetModelVariant == variant
        let isDownloaded = viewModel.engine.downloadedParakeetVariants.contains(variant)
        let lifecycle = parakeetModelLifecycle(for: variant)
        let modelName = lifecycle.modelName
        let downloadSize = approximateDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
        let downloadStatusLabel = isDownloaded
            ? "Downloaded."
            : "\(downloadSize), downloads on first use."
        // The selected build is the one Parakeet loads, so it's protected; only
        // the other, already-downloaded build can be removed from here.
        let canDelete = isDownloaded && !isSelected

        return HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
            Button {
                selectParakeetModelVariant(variant)
            } label: {
                HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.textSecondary)
                        .accessibilityHidden(true)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Text(modelName)
                                .font(DesignSystem.Typography.body.weight(.medium))
                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                            modelVariantStatusBadge(isDownloaded: isDownloaded, size: downloadSize)
                        }
                        Text(variant.coverageSummary)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, DesignSystem.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.engine.speechEngineSwitching)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(modelName). \(variant.displayName). \(variant.coverageSummary) \(downloadStatusLabel)")
            // `.combine` can drop the wrapping Button's role, so assert it explicitly
            // alongside the selected state for VoiceOver.
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])

            if canDelete {
                ModelDeleteIconButton(
                    helpText: "Remove this Parakeet build to free \(downloadSize).",
                    accessibilityLabel: "Delete \(modelName) download"
                ) {
                    pendingModelDeletion = .parakeet(variant)
                }
                .padding(.top, 1)
                .disabled(viewModel.engine.speechEngineSwitching)
            }
        }
    }

    /// Compact trailing badge: green "Downloaded" when present, amber size hint
    /// with a download glyph when the build hasn't been fetched yet. Shared by
    /// the Parakeet and Nemotron build pickers.
    @ViewBuilder
    private func modelVariantStatusBadge(isDownloaded: Bool, size: String) -> some View {
        if isDownloaded {
            HStack(spacing: 4) {
                Circle()
                    .fill(DesignSystem.Colors.successGreen)
                    .frame(width: 6, height: 6)
                Text("Downloaded")
                    .font(DesignSystem.Typography.micro.weight(.medium))
                    .foregroundStyle(DesignSystem.Colors.successGreen)
            }
        } else {
            HStack(spacing: 4) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 10, weight: .semibold))
                Text("\(size) · downloads on first use")
                    .font(DesignSystem.Typography.micro.weight(.medium))
            }
            .foregroundStyle(DesignSystem.Colors.warningAmber)
        }
    }

    /// Mirrors `selectEngine`: pre-checks switch availability so the radio never
    /// flips then reverts. The VM setter (`applyParakeetModelVariantChange`)
    /// drives the actual reload + persistence.
    private func selectParakeetModelVariant(_ variant: ParakeetModelVariant) {
        guard viewModel.engine.parakeetModelVariant != variant,
              !viewModel.engine.speechEngineSwitching else { return }
        Task { @MainActor in
            let availability = await viewModel.engine.refreshSpeechEngineSwitchAvailabilityNow()
            guard availability == .available else {
                viewModel.engine.speechEngineError = EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability)
                return
            }
            withAnimation(DesignSystem.Animation.contentSwap) {
                viewModel.engine.parakeetModelVariant = variant
            }
        }
    }

    @ViewBuilder
    private var engineNemotronModelCard: some View {
        if viewModel.engine.usesSpeechEngine(.nemotron) {
            SettingsCard(
                title: "Nemotron Model",
                subtitle: engineModelSubtitle(
                    "Pick the Beta streaming build: multilingual for broader live preview, English for a smaller English-only path.",
                    for: .nemotron
                ),
                icon: "character.book.closed"
            ) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    nemotronModelOptionRow(.multilingual1120)
                    Divider()
                    nemotronModelOptionRow(.english1120)
                }
            }
            .transition(.opacity)
        }
    }

    private func nemotronModelOptionRow(_ variant: NemotronModelVariant) -> some View {
        let isSelected = viewModel.engine.nemotronModelVariant == variant
        let isDownloaded = viewModel.engine.downloadedNemotronVariants.contains(variant)
        let lifecycle = nemotronModelLifecycle(for: variant)
        let modelName = lifecycle.modelName
        let downloadSize = approximateDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
        let downloadStatusLabel = isDownloaded
            ? "Downloaded."
            : "\(downloadSize), downloads on first use."
        // The selected build is the one Nemotron loads, so it's protected; only
        // the other, already-downloaded build can be removed from here.
        let canDelete = isDownloaded && !isSelected

        return HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
            Button {
                selectNemotronModelVariant(variant)
            } label: {
                HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.textSecondary)
                        .accessibilityHidden(true)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Text(modelName)
                                .font(DesignSystem.Typography.body.weight(.medium))
                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                            modelVariantStatusBadge(isDownloaded: isDownloaded, size: downloadSize)
                        }
                        Text(variant.coverageSummary)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, DesignSystem.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(viewModel.engine.speechEngineSwitching)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(modelName). \(variant.displayName). \(variant.coverageSummary) \(downloadStatusLabel)")
            // `.combine` can drop the wrapping Button's role, so assert it explicitly
            // alongside the selected state for VoiceOver.
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])

            if canDelete {
                ModelDeleteIconButton(
                    helpText: "Remove this Nemotron build to free \(downloadSize).",
                    accessibilityLabel: "Delete \(modelName) download"
                ) {
                    pendingModelDeletion = .nemotron(variant)
                }
                .padding(.top, 1)
                .disabled(viewModel.engine.speechEngineSwitching)
            }
        }
    }

    /// Mirrors `selectParakeetModelVariant` for the Nemotron build picker.
    private func selectNemotronModelVariant(_ variant: NemotronModelVariant) {
        guard viewModel.engine.nemotronModelVariant != variant,
              !viewModel.engine.speechEngineSwitching else { return }
        Task { @MainActor in
            let availability = await viewModel.engine.refreshSpeechEngineSwitchAvailabilityNow()
            guard availability == .available else {
                viewModel.engine.speechEngineError = EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability)
                return
            }
            withAnimation(DesignSystem.Animation.contentSwap) {
                viewModel.engine.nemotronModelVariant = variant
            }
        }
    }

    /// Which Cohere checkpoint Cohere loads. Shown while a route uses Cohere,
    /// and after a Cohere tile tap before any download so the first download
    /// can be a checkpoint other than the default. Unlike the Parakeet and
    /// Nemotron pickers, a row never downloads on selection: each
    /// not-downloaded row has its own Download button, and while a route uses
    /// Cohere only downloaded checkpoints can be selected.
    @ViewBuilder
    private var engineCohereVariantCard: some View {
        if AppFeatures.cohereEngineEnabled,
           viewModel.engine.usesSpeechEngine(.cohere) || cohereModelSetupRequested {
            SettingsCard(
                title: "Cohere Model",
                subtitle: engineModelSubtitle(
                    "The 2.0 models add word timestamps and speaker labels. Nano is the smallest. 03-2026 is the original model, without timestamps.",
                    for: .cohere
                ),
                icon: "character.book.closed"
            ) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    ForEach(Array(CohereModelVariant.allCases.enumerated()), id: \.element) { index, variant in
                        if index > 0 { Divider() }
                        cohereModelOptionRow(variant)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    private func cohereModelOptionRow(_ variant: CohereModelVariant) -> some View {
        let engine = viewModel.engine
        let isSelected = engine.cohereModelVariant == variant
        let isDownloaded = engine.downloadedCohereVariants.contains(variant)
        let isDownloadingThis = engine.cohereDownloading && engine.cohereDownloadingVariant == variant
        let fitsMemory = engine.cohereMeetsMemoryRequirement(for: variant)
        let lifecycle = cohereModelLifecycle(for: variant)
        let modelName = lifecycle.modelName
        let downloadSize = approximateDownloadSize(for: lifecycle, fallback: variant.approximateDownloadSize)
        // While a route uses Cohere, selecting reloads it, so the target must
        // already be on disk; otherwise selecting only saves the choice.
        let canSelect = fitsMemory && (isDownloaded || !engine.usesSpeechEngine(.cohere))
        // The selected checkpoint is protected while a route uses Cohere.
        let canDelete = isDownloaded && !(isSelected && engine.usesSpeechEngine(.cohere))
        let actionsDisabled = engine.speechEngineSwitching || engine.cohereDeleting
        let statusLabel: String
        if !fitsMemory {
            statusLabel = EngineSettingsViewModel.cohereInsufficientMemoryMessage(for: variant)
        } else if isDownloadingThis {
            statusLabel = engine.cohereDownloadDetail ?? "Downloading."
        } else if isDownloaded {
            statusLabel = "Downloaded."
        } else {
            statusLabel = "\(downloadSize), not downloaded."
        }

        return HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
            Button {
                selectCohereModelVariant(variant)
            } label: {
                HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.textSecondary)
                        .accessibilityHidden(true)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: DesignSystem.Spacing.sm) {
                            Text(modelName)
                                .font(DesignSystem.Typography.body.weight(.medium))
                                .foregroundStyle(DesignSystem.Colors.textPrimary)
                            cohereVariantStatusBadge(
                                isDownloaded: isDownloaded,
                                isDownloading: isDownloadingThis,
                                fitsMemory: fitsMemory,
                                size: downloadSize
                            )
                        }
                        Text(fitsMemory ? variant.coverageSummary : statusLabel)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, DesignSystem.Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(actionsDisabled || !canSelect)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(modelName). \(variant.coverageSummary) \(statusLabel)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])

            if isDownloadingThis {
                ProgressView()
                    .controlSize(.small)
                    .padding(.top, 2)
                    .accessibilityLabel("Downloading \(modelName)")
            } else if !isDownloaded, fitsMemory {
                Button("Download") {
                    viewModel.engine.downloadCohereModel(variant: variant)
                }
                .parakeetAction(.secondary)
                .help("Download \(modelName) (\(downloadSize)).")
                .disabled(actionsDisabled || engine.cohereDownloading)
            } else if canDelete {
                ModelDeleteIconButton(
                    helpText: "Remove this Cohere model to free \(downloadSize).",
                    accessibilityLabel: "Delete \(modelName) download"
                ) {
                    pendingModelDeletion = .cohere(variant)
                }
                .padding(.top, 1)
                .disabled(actionsDisabled || engine.cohereDownloading)
            }
        }
    }

    @ViewBuilder
    private func cohereVariantStatusBadge(
        isDownloaded: Bool,
        isDownloading: Bool,
        fitsMemory: Bool,
        size: String
    ) -> some View {
        if isDownloaded {
            modelVariantStatusBadge(isDownloaded: true, size: size)
        } else if isDownloading {
            Text("Downloading")
                .font(DesignSystem.Typography.micro.weight(.medium))
                .foregroundStyle(DesignSystem.Colors.textSecondary)
        } else if fitsMemory {
            Text(size)
                .font(DesignSystem.Typography.micro.weight(.medium))
                .foregroundStyle(DesignSystem.Colors.textSecondary)
        } else {
            Text("Not supported on this Mac")
                .font(DesignSystem.Typography.micro.weight(.medium))
                .foregroundStyle(DesignSystem.Colors.textSecondary)
        }
    }

    /// Mirrors `selectNemotronModelVariant`; the VM setter
    /// (`applyCohereModelVariantChange`) drives the reload and persistence.
    private func selectCohereModelVariant(_ variant: CohereModelVariant) {
        guard viewModel.engine.cohereModelVariant != variant,
              !viewModel.engine.speechEngineSwitching else { return }
        Task { @MainActor in
            let availability = await viewModel.engine.refreshSpeechEngineSwitchAvailabilityNow()
            guard availability == .available else {
                viewModel.engine.speechEngineError = EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability)
                return
            }
            withAnimation(DesignSystem.Animation.contentSwap) {
                viewModel.engine.cohereModelVariant = variant
            }
        }
    }

    /// Cohere-only contextual card: where Cohere runs its model. The choice takes
    /// effect the next time Cohere loads (the engine captures the policy at
    /// construction), so the copy says so rather than implying an instant switch.
    /// Mirrors `engineLanguageCard` (one contextual card, gated on the active
    /// engine, `.transition(.opacity)`).
    @ViewBuilder
    private var engineCohereModelCard: some View {
        @Bindable var engine = viewModel.engine
        if engine.usesSpeechEngine(.cohere) {
            SettingsCard(
                title: "Cohere Performance",
                subtitle: engineModelSubtitle(
                    "GPU can finish Cohere batches faster after Core ML setup. Neural Engine avoids that setup wait. Changes apply next time Cohere loads.",
                    for: .cohere
                ),
                icon: "bolt"
            ) {
                HStack(alignment: .center) {
                    rowText(
                        title: "Compute",
                        detail: "Where Cohere runs its speech model."
                    )
                    Spacer(minLength: DesignSystem.Spacing.md)
                    Picker("Compute", selection: $engine.cohereComputePolicy) {
                        Text("Faster (GPU)").tag(CohereTranscribeEngine.ComputePolicy.gpu)
                        Text("Balanced (ANE)").tag(CohereTranscribeEngine.ComputePolicy.ane)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .tint(DesignSystem.Colors.accent)
                    .frame(width: 240)
                }
                if engine.cohereComputePolicyNeedsRelaunch {
                    Divider()
                    HStack(alignment: .center) {
                        rowText(
                            title: "Not applied yet",
                            detail: viewModel.isMeetingRecordingActive
                                ? "Finish the meeting recording, then relaunch to apply."
                                : "Your change is saved but takes effect after MacParakeet relaunches."
                        )
                        Spacer(minLength: DesignSystem.Spacing.md)
                        Button(coherePolicyRelaunchInFlight ? "Relaunching..." : "Relaunch to apply") {
                            relaunchToApplyComputePolicy()
                        }
                        .parakeetAction(.secondary)
                        .disabled(viewModel.isMeetingRecordingActive || coherePolicyRelaunchInFlight)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    /// Relaunch the app so a changed Cohere compute policy takes effect: the
    /// engine captures its compute units at construction, so the new policy is
    /// only read on the next load. Launches a fresh instance, then terminates
    /// this one through the app's normal teardown. Gated on
    /// `isMeetingRecordingActive` and `coherePolicyRelaunchInFlight` (both here
    /// and on the button) so a relaunch cannot interrupt a recording or spawn
    /// duplicate replacement instances — mirroring the `SparkleUpdateGuard` rule.
    ///
    /// This is the only deliberate `createsNewApplicationInstance` launch in
    /// the app, so the new and old instances briefly coexist (~1–2 s until the
    /// completion handler quits the old one). That overlap is intentional and
    /// safe: the meeting gate above rules out the data-loss case, and the
    /// shared GRDB store serializes with a busy-timeout, so the short window of
    /// two readers/writers resolves without corruption.
    private func relaunchToApplyComputePolicy() {
        guard !viewModel.isMeetingRecordingActive, !coherePolicyRelaunchInFlight else { return }
        coherePolicyRelaunchInFlight = true
        // Force the persisted policy to flush before the replacement instance
        // boots and reads `ComputePolicy.current()`. cfprefsd normally
        // coordinates this across processes, but flushing here removes any
        // ordering doubt so the fresh instance can't load a stale value.
        UserDefaults.standard.synchronize()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { newInstance, error in
            // Only terminate once the replacement instance is actually running.
            // If the launch failed, leave this app running rather than quitting
            // into nothing — the user can retry instead of being stranded.
            guard newInstance != nil, error == nil else {
                Task { @MainActor in
                    coherePolicyRelaunchInFlight = false
                }
                return
            }
            Task { @MainActor in
                NSApplication.shared.terminate(nil)
            }
        }
    }

    @ViewBuilder
    private var engineLanguageCard: some View {
        @Bindable var engine = viewModel.engine
        if engine.usesSpeechEngine(.whisper) {
            SettingsCard(
                title: "Whisper Language",
                subtitle: "Auto-detect works for most files. Pin a language for faster startup or mixed-language audio.",
                icon: "character.bubble"
            ) {
                HStack(alignment: .center) {
                    Text("Default language")
                        .font(DesignSystem.Typography.body)
                    Spacer(minLength: DesignSystem.Spacing.md)
                    LanguagePickerButton(
                        selection: $engine.whisperDefaultLanguage,
                        isDisabled: false
                    )
                }
            }
            .transition(.opacity)
        }
    }

    /// Status chip rolls up the worst severity across engines via
    /// `SettingsStatusRules.localModelsCardStatus`. Inline action button
    /// only renders for actionable states; Repair / Re-download for healthy
    /// models tucks into a `…` menu so calm rows stay calm.
    private var enginesModelsCard: some View {
        SettingsCard(
            title: "Local Models",
            subtitle: "Models live on this Mac. No audio is sent to the cloud.",
            icon: "internaldrive",
            status: enginesModelsCardStatus
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                modelStatusRow(
                    title: "Parakeet",
                    detail: displayedParakeetModelStatusDetail,
                    status: displayedParakeetModelStatus,
                    isWorking: viewModel.engine.parakeetRepairing,
                    actionsDisabled: viewModel.engine.speechEngineSwitching,
                    primaryAction: displayedParakeetModelStatus == .preparing ? nil : parakeetPrimaryAction,
                    overflowActions: displayedParakeetModelStatus == .preparing ? [] : parakeetOverflowActions
                )

                Divider()

                modelStatusRow(
                    title: "Nemotron",
                    detail: displayedNemotronModelStatusDetail,
                    status: displayedNemotronModelStatus,
                    isWorking: viewModel.engine.nemotronDownloading,
                    actionsDisabled: viewModel.engine.speechEngineSwitching,
                    primaryAction: displayedNemotronModelStatus == .preparing ? nil : nemotronPrimaryAction,
                    overflowActions: displayedNemotronModelStatus == .preparing ? [] : nemotronOverflowActions
                )

                Divider()

                modelStatusRow(
                    title: "Whisper",
                    detail: displayedWhisperModelStatusDetail,
                    status: displayedWhisperModelStatus,
                    isWorking: viewModel.engine.whisperDownloading,
                    actionsDisabled: viewModel.engine.speechEngineSwitching,
                    primaryAction: displayedWhisperModelStatus == .preparing ? nil : whisperPrimaryAction,
                    overflowActions: displayedWhisperModelStatus == .preparing ? [] : whisperOverflowActions
                )

                if shouldShowCohereModelRow {
                    Divider()

                    modelStatusRow(
                        title: "Cohere",
                        detail: displayedCohereModelStatusDetail,
                        status: displayedCohereModelStatus,
                        isWorking: viewModel.engine.cohereDownloading,
                        actionsDisabled: viewModel.engine.speechEngineSwitching,
                        primaryAction: displayedCohereModelStatus == .preparing ? nil : coherePrimaryAction,
                        overflowActions: displayedCohereModelStatus == .preparing ? [] : cohereOverflowActions
                    )
                }
            }
        }
    }

    private var engineSelectorCardStatus: SettingsCardStatus? {
        if viewModel.engine.speechEngineSwitchStalled {
            return SettingsCardStatus(.required, label: "Taking too long")
        }
        if viewModel.engine.speechEngineSwitchFinishingInBackground {
            return SettingsCardStatus(.recommended, label: "Still compiling")
        }
        if viewModel.engine.speechEngineSwitching {
            return SettingsCardStatus(.recommended, label: speechEngineSwitchTitle)
        }
        if viewModel.engine.speechEngineError != nil {
            return SettingsCardStatus(.required, label: "Action needed")
        }
        return nil
    }

    private var speechEngineSwitchBannerState: (title: String, detail: String)? {
        if viewModel.engine.speechEngineSwitchFinishingInBackground,
           !viewModel.engine.speechEngineSwitching,
           let target = viewModel.engine.abandonedSpeechEngineSwitchTarget
        {
            return (
                "Still compiling in the background",
                EngineSettingsViewModel.finishingAbandonedSpeechEngineSwitchDetail(for: target)
            )
        }
        guard viewModel.engine.speechEngineSwitching else { return nil }
        if viewModel.engine.speechEngineSwitchStalled {
            let detail = viewModel.engine.speechEngineSwitchDetail
                ?? EngineSettingsViewModel.stalledSpeechEngineSwitchDetail(
                    for: currentSpeechEngineSwitchTarget
                )
            return ("This is taking too long", detail)
        }
        let phase = viewModel.engine.speechEngineSwitchDetail ?? "Preparing speech engine..."
        return (
            speechEngineSwitchTitle,
            "\(phase) Dictation, file transcription, and meetings pause until this finishes."
        )
    }

    /// Title for the switch banner / status chip. A Parakeet/Nemotron *build*
    /// swap keeps the engine selection unchanged, so "Switching to …" would be
    /// wrong — show "Updating … model" instead.
    private var speechEngineSwitchTitle: String {
        if viewModel.engine.isParakeetVariantSwitch {
            return "Updating Parakeet model"
        }
        if viewModel.engine.isNemotronVariantSwitch {
            return "Updating Nemotron model"
        }
        if viewModel.engine.isCohereVariantSwitch {
            return "Updating Cohere model"
        }
        let target = currentSpeechEngineSwitchTarget
        switch target {
        case .parakeet:
            return "Switching to Parakeet"
        case .nemotron:
            return "Preparing Nemotron"
        case .whisper:
            return "Preparing Whisper"
        case .cohere:
            return "Preparing Cohere"
        }
    }

    private var enginesModelsCardStatus: SettingsCardStatus? {
        SettingsStatusRules.localModelsCardStatus(
            parakeet: displayedParakeetModelStatus,
            nemotron: displayedNemotronModelStatus,
            whisper: displayedWhisperModelStatus,
            cohere: displayedCohereModelStatus,
            cohereEnabled: shouldShowCohereModelRow,
            activeEngine: viewModel.engine.speechEnginePreference
        )
    }

    private var shouldShowCohereModelRow: Bool {
        AppFeatures.cohereEngineEnabled || viewModel.engine.usesSpeechEngine(.cohere)
    }

    private var currentSpeechEngineSwitchTarget: SpeechEnginePreference {
        viewModel.engine.speechEngineSwitchTarget ?? viewModel.engine.speechEnginePreference
    }

    private func engineSwitchUnavailableReason(for engine: SpeechEnginePreference) -> String? {
        guard viewModel.engine.speechEnginePreference != engine else { return nil }
        if engine == .cohere, !viewModel.engine.cohereMeetsMemoryRequirement {
            return viewModel.engine.selectedCohereInsufficientMemoryMessage
        }
        return viewModel.engine.speechEngineSwitchUnavailableMessage
    }

    private var displayedParakeetModelStatus: SettingsViewModel.LocalModelStatus {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .parakeet else {
            return viewModel.engine.parakeetStatus
        }
        return .preparing
    }

    private var displayedParakeetModelStatusDetail: String {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .parakeet else {
            return viewModel.engine.parakeetStatusDetail
        }
        return viewModel.engine.speechEngineSwitchDetail ?? "Loading Parakeet with Core ML..."
    }

    private var displayedWhisperModelStatus: SettingsViewModel.LocalModelStatus {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .whisper else {
            return viewModel.engine.whisperModelStatus
        }
        return .preparing
    }

    private var displayedWhisperModelStatusDetail: String {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .whisper else {
            return viewModel.engine.whisperModelStatusDetail
        }
        return viewModel.engine.speechEngineSwitchDetail ?? "Optimizing Whisper for this Mac..."
    }

    private var displayedNemotronModelStatus: SettingsViewModel.LocalModelStatus {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .nemotron else {
            return viewModel.engine.nemotronModelStatus
        }
        return .preparing
    }

    private var displayedCohereModelStatus: SettingsViewModel.LocalModelStatus {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .cohere else {
            return viewModel.engine.cohereModelStatus
        }
        return .preparing
    }

    private var displayedCohereModelStatusDetail: String {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .cohere else {
            return viewModel.engine.cohereModelStatusDetail
        }
        return viewModel.engine.speechEngineSwitchDetail
            ?? "Loading \(viewModel.engine.cohereModelVariant.modelName) with Core ML..."
    }

    private var displayedNemotronModelStatusDetail: String {
        guard viewModel.engine.speechEngineSwitching,
              currentSpeechEngineSwitchTarget == .nemotron else {
            return viewModel.engine.nemotronModelStatusDetail
        }
        return viewModel.engine.speechEngineSwitchDetail ?? "Loading \(viewModel.engine.nemotronModelVariant.modelName) with Core ML..."
    }

    private func speechEngineSwitchBanner(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.md) {
                if viewModel.engine.speechEngineSwitchStalled {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DesignSystem.Colors.warningAmber)
                        .frame(width: 18, height: 18)
                } else {
                    ParakeetSpinner(.inline)
                        .frame(width: 18, height: 18)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DesignSystem.Typography.bodySmall.weight(.semibold))
                    Text(detail)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: DesignSystem.Spacing.md)
            }

            if viewModel.engine.speechEngineSwitchStalled {
                Button("Use previous engine") {
                    viewModel.engine.leaveStalledSpeechEngineSwitch()
                }
                .parakeetAction(.secondary)
                .help("Restores the previous engine in Settings. Core ML keeps compiling and is not cancelled. Speech stays paused until that finishes.")
            }
        }
        .padding(.horizontal, DesignSystem.Spacing.md)
        .padding(.vertical, DesignSystem.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.warningAmber.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .strokeBorder(DesignSystem.Colors.warningAmber.opacity(0.28), lineWidth: 0.5)
        )
        .accessibilityElement(
            children: viewModel.engine.speechEngineSwitchStalled ? .contain : .combine
        )
    }

    /// Routes a tile click through a confirmation step. The VM's eventual
    /// setter still validates and performs the actual switch, but the first tap
    /// no longer starts a potentially multi-minute engine reload by surprise.
    private func selectEngine(_ engine: SpeechEnginePreference) {
        guard viewModel.engine.speechEnginePreference != engine,
              !viewModel.engine.speechEngineSwitching,
              viewModel.engine.pendingSpeechEngineSwitchConfirmation == nil else { return }
        Task { @MainActor in
            let availability = await viewModel.engine.refreshSpeechEngineSwitchAvailabilityNow()
            guard availability == .available else {
                viewModel.engine.speechEngineError = EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability)
                return
            }
            withAnimation(DesignSystem.Animation.contentSwap) {
                viewModel.engine.requestSpeechEngineSwitchConfirmation(to: engine)
            }
        }
    }

    /// Drives `EngineDownloadBanner` visibility + content. Returns nil
    /// unless Whisper is the actively-selected engine — Parakeet users
    /// shouldn't be nagged to download a model they may never use; for
    /// them, Whisper's status sits in the tile footer + Local Models card
    /// and is surfaced only if they explicitly switch.
    ///
    /// When Whisper IS selected: returns nil for usable (`.ready` /
    /// `.notLoaded`) or transient (`.preparing` / `.checking` / `.unknown`)
    /// states, and a populated state when the user needs to act (download,
    /// wait, retry).
    /// The banner stays mounted across `.notDownloaded` → `.repairing` →
    /// terminal state so the action surface doesn't blink out on click.
    private var whisperDownloadBannerState: (mode: EngineDownloadBanner.Mode, subtitle: String)? {
        guard viewModel.engine.speechEnginePreference == .whisper else { return nil }
        if viewModel.engine.whisperDownloading {
            return (.downloading, viewModel.engine.whisperModelStatusDetail)
        }
        switch viewModel.engine.whisperModelStatus {
        case .notDownloaded:
            let size = approximateDownloadSize(for: whisperModelLifecycle, fallback: "632 MB")
            return (.download, "\(size) · broad-language file and retranscription fallback")
        case .repairing:
            return (.downloading, viewModel.engine.whisperModelStatusDetail)
        case .failed:
            return (.retry, viewModel.engine.whisperModelStatusDetail)
        case .ready, .notLoaded, .preparing, .checking, .unknown:
            return nil
        }
    }

    private var nemotronDownloadBannerState: (mode: EngineDownloadBanner.Mode, subtitle: String)? {
        guard viewModel.engine.speechEnginePreference == .nemotron else { return nil }
        if viewModel.engine.nemotronDownloading {
            return (.downloading, viewModel.engine.nemotronModelStatusDetail)
        }
        switch viewModel.engine.nemotronModelStatus {
        case .notDownloaded:
            let lifecycle = nemotronModelLifecycle(for: viewModel.engine.nemotronModelVariant)
            let size = approximateDownloadSize(
                for: lifecycle,
                fallback: viewModel.engine.nemotronModelVariant.approximateDownloadSize
            )
            let qualityNote = nemotronUsesFixedLanguage(viewModel.engine.nemotronModelVariant)
                ? "quality still being validated"
                : "quality varies by language"
            return (.download, "\(size) · Beta streaming model, \(qualityNote)")
        case .repairing:
            return (.downloading, viewModel.engine.nemotronModelStatusDetail)
        case .failed:
            return (.retry, viewModel.engine.nemotronModelStatusDetail)
        case .ready, .notLoaded, .preparing, .checking, .unknown:
            return nil
        }
    }

    private var cohereDownloadBannerState: (mode: EngineDownloadBanner.Mode, subtitle: String)? {
        guard viewModel.engine.speechEnginePreference == .cohere else {
            return nil
        }
        if viewModel.engine.cohereDownloading {
            return (.downloading, viewModel.engine.cohereModelStatusDetail)
        }
        switch viewModel.engine.cohereModelStatus {
        case .notDownloaded:
            let variant = viewModel.engine.cohereModelVariant
            let size = sentenceStartDownloadSize(for: cohereModelLifecycle, fallback: variant.approximateDownloadSize)
            let output = variant.providesWordTimestamps
                ? "local batch transcripts with word timestamps, no preview"
                : "local batch transcripts, no preview or timestamps"
            return (.download, "\(size) · \(output)")
        case .repairing:
            return (.downloading, viewModel.engine.cohereModelStatusDetail)
        case .failed:
            return (.retry, viewModel.engine.cohereModelStatusDetail)
        case .ready, .notLoaded, .preparing, .checking, .unknown:
            return nil
        }
    }

    /// Pre-empts every "Whisper isn't ready" state so the user never sees
    /// a briefly-selected-then-reverted tile. Mirrors the VM's
    /// `isWhisperModelAvailable` (`ready` or `notLoaded`); for everything
    /// else we set a state-specific inline message and leave the user on
    /// Parakeet. `.checking` and `.unknown` are transient inspections that
    /// usually settle within a frame, so we let those fall through to the
    /// VM's normal accept/revert path rather than rejecting prematurely.
    private func handleWhisperTileTap() {
        switch viewModel.engine.whisperModelStatus {
        case .ready, .notLoaded:
            selectEngine(.whisper)
        case .notDownloaded:
            viewModel.engine.speechEngineError = "Download the Whisper model from Local Models below before switching engines."
        case .repairing:
            viewModel.engine.speechEngineError = "Whisper model is downloading — switch engines once it finishes."
        case .preparing:
            viewModel.engine.speechEngineError = "Whisper is preparing for this Mac — switch engines once it finishes."
        case .failed:
            viewModel.engine.speechEngineError = "Whisper model failed to load — retry below."
        case .checking, .unknown:
            selectEngine(.whisper)
        }
    }

    private func handleNemotronTileTap() {
        switch viewModel.engine.nemotronModelStatus {
        case .ready, .notLoaded:
            selectEngine(.nemotron)
        case .notDownloaded:
            viewModel.engine.speechEngineError = "Download the \(viewModel.engine.nemotronModelVariant.displayName) Nemotron model below before switching engines."
        case .repairing:
            viewModel.engine.speechEngineError = "Nemotron model is downloading — switch engines once it finishes."
        case .preparing:
            viewModel.engine.speechEngineError = "Nemotron is preparing for this Mac — switch engines once it finishes."
        case .failed:
            viewModel.engine.speechEngineError = "Nemotron model failed to load — retry below."
        case .checking, .unknown:
            selectEngine(.nemotron)
        }
    }

    private func handleCohereTileTap() {
        switch viewModel.engine.cohereModelStatus {
        case .ready, .notLoaded:
            selectEngine(.cohere)
        case .notDownloaded:
            withAnimation(DesignSystem.Animation.contentSwap) {
                cohereModelSetupRequested = true
            }
            viewModel.engine.speechEngineError = "Choose a Cohere model below and download it before switching engines."
        case .repairing:
            viewModel.engine.speechEngineError = "\(viewModel.engine.cohereModelVariant.modelName) is downloading \u{2014} switch engines once it finishes."
        case .preparing:
            viewModel.engine.speechEngineError = "Cohere is preparing for this Mac \u{2014} switch engines once it finishes."
        case .failed:
            viewModel.engine.speechEngineError = "\(viewModel.engine.cohereModelVariant.modelName) failed to load \u{2014} retry below."
        case .checking, .unknown:
            selectEngine(.cohere)
        }
    }

    private var parakeetPrimaryAction: ModelRowAction? {
        switch viewModel.engine.parakeetStatus {
        case .failed:
            return ModelRowAction(
                label: "Retry",
                isProminent: true,
                help: "Re-run Parakeet setup and load the model again."
            ) {
                viewModel.engine.repairParakeetModel()
            }
        case .notDownloaded:
            return ModelRowAction(
                label: "Download",
                isProminent: true,
                help: "Download and load the local Parakeet model."
            ) {
                viewModel.engine.repairParakeetModel()
            }
        default:
            return nil
        }
    }

    /// Parakeet's Local Models overflow keeps just "Repair…". Per-build delete
    /// lives in the Parakeet Model card, where each build is listed with its own
    /// download badge — that's the unambiguous place to remove the build you're
    /// not using (this row represents whichever build is active).
    private var parakeetOverflowActions: [ModelRowAction] {
        switch viewModel.engine.parakeetStatus {
        case .ready, .notLoaded:
            return [ModelRowAction(
                label: "Repair…",
                isProminent: false,
                help: "Re-validate the Parakeet files and load the model again."
            ) {
                viewModel.engine.repairParakeetModel()
            }]
        default:
            return []
        }
    }

    private var whisperPrimaryAction: ModelRowAction? {
        switch viewModel.engine.whisperModelStatus {
        case .notDownloaded:
            return ModelRowAction(
                label: "Download",
                isProminent: true,
                help: "Download Whisper Large v3 Turbo for multilingual transcription."
            ) {
                viewModel.engine.downloadWhisperModel()
            }
        case .failed:
            return ModelRowAction(
                label: "Retry",
                isProminent: true,
                help: "Try downloading the Whisper model again."
            ) {
                viewModel.engine.downloadWhisperModel()
            }
        default:
            return nil
        }
    }

    private var nemotronPrimaryAction: ModelRowAction? {
        switch viewModel.engine.nemotronModelStatus {
        case .notDownloaded:
            return ModelRowAction(
                label: "Download",
                isProminent: true,
                help: "Download the selected Nemotron build for local speech recognition."
            ) {
                viewModel.engine.downloadNemotronModel()
            }
        case .failed:
            return ModelRowAction(
                label: "Retry",
                isProminent: true,
                help: "Try downloading the Nemotron model again."
            ) {
                viewModel.engine.downloadNemotronModel()
            }
        default:
            return nil
        }
    }

    private var coherePrimaryAction: ModelRowAction? {
        // No download/retry affordance on a Mac that can't run Cohere; the engine
        // tile already explains the 16 GB requirement, and the VM guards the
        // download path regardless.
        guard viewModel.engine.cohereMeetsMemoryRequirement else { return nil }
        switch viewModel.engine.cohereModelStatus {
        case .notDownloaded:
            return ModelRowAction(
                label: "Download",
                isProminent: true,
                help: "Download \(viewModel.engine.cohereModelVariant.modelName) for local speech recognition."
            ) {
                viewModel.engine.downloadCohereModel()
            }
        case .failed:
            return ModelRowAction(
                label: "Retry",
                isProminent: true,
                help: "Try downloading \(viewModel.engine.cohereModelVariant.modelName) again."
            ) {
                viewModel.engine.downloadCohereModel()
            }
        default:
            return nil
        }
    }

    private var nemotronOverflowActions: [ModelRowAction] {
        switch viewModel.engine.nemotronModelStatus {
        case .ready, .notLoaded:
            var actions = [ModelRowAction(
                label: "Repair…",
                isProminent: false,
                help: "Re-check the Nemotron files and re-download any missing model assets."
            ) {
                viewModel.engine.downloadNemotronModel()
            }]
            if !viewModel.engine.usesSpeechEngine(.nemotron) {
                actions.append(ModelRowAction(
                    label: "Delete download…",
                    isProminent: false,
                    isDestructive: true,
                    help: "Remove the selected Nemotron build's download from this Mac."
                ) {
                    pendingModelDeletion = .nemotron(viewModel.engine.nemotronModelVariant)
                })
            }
            return actions
        default:
            return []
        }
    }

    private var whisperOverflowActions: [ModelRowAction] {
        switch viewModel.engine.whisperModelStatus {
        case .ready, .notLoaded:
            // Symmetric with Parakeet's "Repair…" — both engines surface the
            // same affordance to the user. Underneath, Parakeet re-runs warmup
            // (which downloads if files are missing); Whisper re-runs the
            // download (no-op via HuggingFace cache when files are intact).
            // The user shouldn't have to reason about that asymmetry.
            var actions = [ModelRowAction(
                label: "Repair…",
                isProminent: false,
                help: "Re-check the Whisper files and re-download any missing model assets."
            ) {
                viewModel.engine.downloadWhisperModel()
            }]
            // Offer delete only when Whisper isn't the active engine — deleting
            // the in-use model would force a silent re-download next time.
            if !viewModel.engine.usesSpeechEngine(.whisper) {
                actions.append(ModelRowAction(
                    label: "Delete download…",
                    isProminent: false,
                    isDestructive: true,
                    help: "Remove the configured Whisper model download from this Mac."
                ) {
                    pendingModelDeletion = .whisper
                })
            }
            return actions
        default:
            return []
        }
    }

    private var cohereOverflowActions: [ModelRowAction] {
        var actions: [ModelRowAction] = []
        switch viewModel.engine.cohereModelStatus {
        case .ready, .notLoaded:
            actions.append(ModelRowAction(
                label: "Repair…",
                isProminent: false,
                help: "Re-check \(viewModel.engine.cohereModelVariant.modelName) files and re-download any missing model assets."
            ) {
                viewModel.engine.downloadCohereModel()
            })
        case .failed, .notDownloaded:
            break
        default:
            return []
        }
        if viewModel.engine.canDeleteCohereModel,
           !viewModel.engine.usesSpeechEngine(.cohere) {
            actions.append(ModelRowAction(
                label: "Delete download…",
                isProminent: false,
                isDestructive: true,
                help: "Remove the \(viewModel.engine.cohereModelVariant.modelName) download from this Mac."
            ) {
                pendingModelDeletion = .cohere(viewModel.engine.cohereModelVariant)
            })
        }
        return actions
    }

    fileprivate struct ModelRowAction: Identifiable {
        var id: String { label }
        let label: String
        let isProminent: Bool
        let isDestructive: Bool
        let help: String?
        let run: () -> Void

        init(
            label: String,
            isProminent: Bool,
            isDestructive: Bool = false,
            help: String? = nil,
            run: @escaping () -> Void
        ) {
            self.label = label
            self.isProminent = isProminent
            self.isDestructive = isDestructive
            self.help = help
            self.run = run
        }
    }

    private struct ModelDeleteIconButton: View {
        let helpText: String
        let accessibilityLabel: String
        let action: () -> Void

        @State private var isHovered = false

        var body: some View {
            Button(role: .destructive, action: action) {
                Image(systemName: "trash")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? DesignSystem.Colors.errorRed : DesignSystem.Colors.textTertiary)
                    .frame(width: 26, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isHovered ? DesignSystem.Colors.errorRed.opacity(0.10) : .clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(helpText)
            .accessibilityLabel(accessibilityLabel)
        }
    }

    /// Roll-up of the three permissions. `.required` if any core gate is
    /// missing; Screen Recording is only required by meeting source modes that
    /// capture system audio.
    private var permissionsCardStatus: SettingsCardStatus? {
        SettingsStatusRules.permissionsCardStatus(
            meetingRecordingEnabled: AppFeatures.meetingRecordingEnabled,
            microphoneGranted: viewModel.microphoneGranted,
            accessibilityGranted: viewModel.accessibilityGranted,
            screenRecordingGranted: viewModel.screenRecordingGranted,
            meetingAudioSourceMode: viewModel.meetingAudioSourceMode
        )
    }

    private var permissionsCard: some View {
        let permissionsSubtitle = AppFeatures.meetingRecordingEnabled
            ? "Dictation and meetings use these. File transcription does not."
            : "Dictation uses these. File transcription does not."

        return SettingsCard(
            title: "Permissions",
            subtitle: permissionsSubtitle,
            icon: "lock.shield",
            status: permissionsCardStatus
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                permissionStatusRow(
                    title: "Microphone",
                    detail: "Dictation and microphone meetings."
                ) {
                    if !viewModel.microphoneGranted {
                        microphonePermissionActionButton
                    }
                    permissionPill(granted: viewModel.microphoneGranted)
                }

                Divider()

                permissionStatusRow(
                    title: "Accessibility",
                    detail: "Global hotkey and paste."
                ) {
                    if !viewModel.accessibilityGranted {
                        permissionLink("Settings") {
                            openAccessibilitySettings()
                        }
                    }
                    permissionPill(granted: viewModel.accessibilityGranted)
                }

                if AppFeatures.meetingRecordingEnabled {
                    Divider()

                    let needsScreenRecordingAction = viewModel.meetingAudioSourceMode.capturesSystemAudio
                        && !viewModel.screenRecordingGranted
                    permissionStatusRow(
                        title: "Screen & System Audio",
                        detail: "Meetings that include other people's audio. MacParakeet does not record your screen."
                    ) {
                        if needsScreenRecordingAction {
                            permissionLink("Allow") {
                                viewModel.requestScreenRecordingAccess()
                            }
                        }
                        screenRecordingPermissionPill
                    }
                }
            }
        }
    }

    // MARK: - Privacy

    private var privacyCard: some View {
        settingsCard(
            title: "Privacy",
            subtitle: "Speech recognition stays on your Mac. Optional network features use only text you choose.",
            icon: "hand.raised"
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                settingsToggleRow(
                    title: "Help improve MacParakeet",
                    detail: "Send non-identifying usage statistics like feature popularity and performance metrics. No personal data is collected.",
                    isOn: $viewModel.telemetryEnabled
                )
                Button {
                    if let url = URL(string: "https://github.com/moona3k/macparakeet/blob/main/docs/telemetry.md") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("See the full event catalog")
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.link)
                .font(DesignSystem.Typography.caption)
                .accessibilityHint("Opens the telemetry documentation on GitHub in your browser.")
            }
        }
    }

    // MARK: - Updates

    private var updatesCard: some View {
        settingsCard(
            title: "Updates",
            subtitle: "Keep MacParakeet up to date.",
            icon: "arrow.triangle.2.circlepath"
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                HStack {
                    Toggle("Automatically check for updates", isOn: $automaticallyChecksForUpdates)
                        .onChange(of: automaticallyChecksForUpdates) { _, newValue in
                            updater.automaticallyChecksForUpdates = newValue
                        }
                        .font(DesignSystem.Typography.body)
                }

                HStack {
                    Toggle("Automatically download updates", isOn: $automaticallyDownloadsUpdates)
                        .onChange(of: automaticallyDownloadsUpdates) { _, newValue in
                            updater.automaticallyDownloadsUpdates = newValue
                        }
                        .font(DesignSystem.Typography.body)
                        .disabled(!automaticallyChecksForUpdates)
                }

                Divider()

                HStack {
                    rowText(
                        title: "Manual check",
                        detail: "Check for a new version right now."
                    )
                    Spacer()
                    Button("Check for Updates...") {
                        updater.checkForUpdates()
                    }
                    .parakeetAction(.primaryProminent)
                    .disabled(!updater.canCheckForUpdates)
                }
            }
        }
    }

    // MARK: - Onboarding

    private var onboardingCard: some View {
        settingsCard(
            title: "Setup",
            subtitle: "Re-run the guided setup if something isn't working.",
            icon: "arrow.counterclockwise"
        ) {
            HStack {
                rowText(
                    title: "Run setup again",
                    detail: "Re-opens guided setup for permissions and model download."
                )
                Spacer()
                Button("Open Setup...") {
                    NotificationCenter.default.post(name: .macParakeetOpenOnboarding, object: nil)
                }
                .parakeetAction(.primaryProminent)
            }
        }
    }

    // MARK: - About

    private var aboutCard: some View {
        let identity = BuildIdentity.current
        return settingsCard(
            title: "About",
            subtitle: "Version info and diagnostics.",
            icon: "info.circle"
        ) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                HStack(spacing: DesignSystem.Spacing.md) {
                    SpinnerRingView(size: 18, revolutionDuration: 8.0, tintColor: DesignSystem.Colors.accent)
                        .opacity(0.6)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("MacParakeet \(identity.version) (\(identity.buildNumber))")
                            .font(DesignSystem.Typography.body)
                        Text("Fast, private, local-first voice for Mac")
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button(copiedBuildIdentity ? "Copied" : "Copy Build Info") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(buildIdentityReport(identity), forType: .string)
                        copiedBuildIdentity = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.2))
                            copiedBuildIdentity = false
                        }
                    }
                    .parakeetAction(.secondary)
                }

                Divider()

                aboutRow(label: "Source", value: identity.buildSource)
                aboutRow(label: "Commit", value: identity.gitCommit)
                aboutRow(label: "Built", value: identity.buildDateUTC)
                aboutRow(label: "Executable", value: identity.executablePath)
            }
        }
    }

    // MARK: - Reusable UI

    @ViewBuilder
    private func settingsCard<Content: View>(
        title: String,
        subtitle: String,
        icon: String,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        SettingsCard(title: title, subtitle: subtitle, icon: icon, content: content)
    }

    private func settingsToggleRow(
        title: String,
        detail: String,
        isBeta: Bool = false,
        isOn: Binding<Bool>
    ) -> some View {
        SettingsToggleRow(title: title, detail: detail, isBeta: isBeta, isOn: isOn)
    }

    private func rowText(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DesignSystem.Typography.body)
            Text(detail)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// One row: the explanation takes the remaining width, and the status pill is
    /// always the trailing edge so every permission lines up. A missing
    /// permission has one quiet action immediately beside its pill.
    private func permissionStatusRow<Accessory: View>(
        title: String,
        detail: String,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
            rowText(title: title, detail: detail)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .center, spacing: 10) {
                accessory()
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func permissionLink(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(DesignSystem.Typography.caption.weight(.medium))
            .foregroundStyle(DesignSystem.Colors.accent)
    }

    private func metricTile(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(DesignSystem.Typography.micro)
                .foregroundStyle(.secondary)
            Text(value)
                .font(DesignSystem.Typography.sectionTitle)
            Text(detail)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignSystem.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.surfaceElevated)
        )
    }

    private func modelStatusRow(
        title: String,
        detail: String,
        status: SettingsViewModel.LocalModelStatus,
        isWorking: Bool,
        actionsDisabled: Bool = false,
        primaryAction: ModelRowAction?,
        overflowActions: [ModelRowAction]
    ) -> some View {
        HStack(alignment: .center, spacing: DesignSystem.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DesignSystem.Typography.body)
                Text(detail)
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: DesignSystem.Spacing.sm)

            HStack(spacing: DesignSystem.Spacing.sm) {
                modelStatusPill(status)
                    .help(modelStatusHelp(status))

                Group {
                    if let action = primaryAction {
                        modelRowPrimaryButton(
                            action: action,
                            isWorking: isWorking,
                            actionsDisabled: actionsDisabled
                        )
                    } else if !overflowActions.isEmpty,
                              !actionsDisabled,
                              !isWorking,
                              status != .checking,
                              status != .repairing,
                              status != .preparing {
                        Menu {
                            ForEach(overflowActions) { action in
                                Button(role: action.isDestructive ? .destructive : nil, action: action.run) {
                                    Text(action.label)
                                }
                                .help(action.help ?? action.label)
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 22, height: 22)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(overflowActions.count == 1 ? (overflowActions[0].help ?? "More actions") : "More actions")
                        .accessibilityLabel("More actions")
                    } else if isWorking || status == .checking || status == .repairing || status == .preparing {
                        ParakeetSpinner(.inline)
                            .frame(width: 22, height: 22)
                    } else {
                        Color.clear.frame(width: 22, height: 22)
                    }
                }
                .frame(minWidth: 22, alignment: .trailing)
            }
        }
    }

    @ViewBuilder
    private func modelRowPrimaryButton(
        action: ModelRowAction,
        isWorking: Bool,
        actionsDisabled: Bool
    ) -> some View {
        let label = isWorking ? "Working…" : action.label
        if action.isProminent {
            Button(label, action: action.run)
                .parakeetAction(.primaryProminent)
                .controlSize(.small)
                .disabled(isWorking || actionsDisabled)
                .help(action.help ?? action.label)
        } else {
            Button(label, action: action.run)
                .parakeetAction(.secondary)
                .controlSize(.small)
                .disabled(isWorking || actionsDisabled)
                .help(action.help ?? action.label)
        }
    }

    // MARK: - Dictation Mode Guide

    private var dictationModeGuide: some View {
        VStack(spacing: 0) {
            if !viewModel.pushToTalkHotkeyTrigger.isDisabled {
                modeShortcutRow(
                    keys: [viewModel.pushToTalkHotkeyTrigger.shortSymbol],
                    separator: nil,
                    verb: "Hold",
                    action: "Push to talk",
                    detail: "Release to stop"
                )
            }

            if !viewModel.pushToTalkHotkeyTrigger.isDisabled && !viewModel.hotkeyTrigger.isDisabled {
                Divider()
                    .padding(.leading, 108)
            }

            if !viewModel.hotkeyTrigger.isDisabled {
                modeShortcutRow(
                    keys: [viewModel.hotkeyTrigger.shortSymbol],
                    separator: nil,
                    verb: usesSharedDictationGesture ? "Double-tap" : "Tap",
                    action: "Hands-free mode",
                    detail: "Tap again to stop"
                )
            }

            if (!viewModel.pushToTalkHotkeyTrigger.isDisabled || !viewModel.hotkeyTrigger.isDisabled)
                && !viewModel.dictationAIPolishHotkeyTrigger.isDisabled
            {
                Divider()
                    .padding(.leading, 108)
            }

            if !viewModel.dictationAIPolishHotkeyTrigger.isDisabled {
                modeShortcutRow(
                    keys: [viewModel.dictationAIPolishHotkeyTrigger.shortSymbol],
                    separator: nil,
                    verb: "Tap",
                    action: "AI polish",
                    detail: "Cleans this dictation"
                )
            }
        }
        .padding(DesignSystem.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.surfaceElevated)
        )
    }

    private var additionalShortcutsDetail: String {
        let handsFree = viewModel.alternateHandsFreeHotkeyTrigger
        let pushToTalk = viewModel.alternatePushToTalkHotkeyTrigger
        var parts: [String] = []
        if !pushToTalk.isDisabled { parts.append("Hold " + pushToTalk.displayName) }
        if !handsFree.isDisabled {
            let shared = HotkeyTrigger.isSharedDictationGesture(handsFree: handsFree, pushToTalk: pushToTalk)
            parts.append((shared ? "Double-tap " : "Tap ") + handsFree.displayName)
        }
        return parts.isEmpty ? "Optional second shortcuts for another keyboard." : parts.joined(separator: " · ")
    }

    private var usesSharedDictationGesture: Bool {
        HotkeyTrigger.isSharedDictationGesture(
            handsFree: viewModel.hotkeyTrigger,
            pushToTalk: viewModel.pushToTalkHotkeyTrigger
        )
    }

    private var handsFreeHotkeyDetail: String {
        if usesSharedDictationGesture {
            return "Double-tap to start; tap again to stop."
        }
        return "Tap to start; tap again to stop."
    }

    private var pushToTalkHotkeyDisplayLabelOverride: String? {
        SettingsDictationHotkeyDisplay.pushToTalkDisplayLabelOverride(
            pushToTalk: viewModel.pushToTalkHotkeyTrigger,
            handsFree: viewModel.hotkeyTrigger
        )
    }

    private var handsFreeHotkeyDisplayLabelOverride: String? {
        SettingsDictationHotkeyDisplay.handsFreeDisplayLabelOverride(
            handsFree: viewModel.hotkeyTrigger,
            pushToTalk: viewModel.pushToTalkHotkeyTrigger
        )
    }

    private var handsFreeHotkeyDefaultLabelOverride: String? {
        SettingsDictationHotkeyDisplay.handsFreeDefaultLabelOverride(
            pushToTalk: viewModel.pushToTalkHotkeyTrigger
        )
    }

    private func modeShortcutRow(
        keys: [String],
        separator: String?,
        verb: String,
        action: String,
        detail: String
    ) -> some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            HStack(spacing: 3) {
                if keys.count == 2, let sep = separator {
                    miniSettingsKeyCap(keys[0])
                    Text(sep)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                    miniSettingsKeyCap(keys[1])
                } else {
                    Text(verb)
                        .font(DesignSystem.Typography.micro)
                        .foregroundStyle(.secondary)
                    miniSettingsKeyCap(keys[0])
                }
            }
            .frame(minWidth: 100, alignment: .leading)

            Text(action)
                .font(DesignSystem.Typography.bodySmall.weight(.medium))

            Spacer()

            Text(detail)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }

    private func miniSettingsKeyCap(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(DesignSystem.Colors.cardBackground)
                    .shadow(color: .black.opacity(0.06), radius: 0.5, x: 0, y: 0.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 0.5)
            )
    }

    // MARK: - Helpers

    private func aboutRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(DesignSystem.Typography.micro)
                .foregroundStyle(.secondary)
            Text(value)
                .font(DesignSystem.Typography.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func buildIdentityReport(_ identity: BuildIdentity) -> String {
        [
            "MacParakeet Build Identity",
            "Version: \(identity.version)",
            "Build: \(identity.buildNumber)",
            "Source: \(identity.buildSource)",
            "Commit: \(identity.gitCommit)",
            "Built: \(identity.buildDateUTC)",
            "Executable: \(identity.executablePath)",
            "Bundle: \(identity.bundlePath)",
        ]
        .joined(separator: "\n")
    }

    @ViewBuilder
    private func permissionPill(granted: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 10))
            Text(granted ? "Granted" : "Not Granted")
                .font(DesignSystem.Typography.micro)
        }
        .foregroundStyle(granted ? DesignSystem.Colors.successGreen : DesignSystem.Colors.errorRed)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(granted ? DesignSystem.Colors.successGreen.opacity(0.1) : DesignSystem.Colors.errorRed.opacity(0.1))
        )
    }

    @ViewBuilder
    private var screenRecordingPermissionPill: some View {
        if viewModel.screenRecordingGranted || viewModel.meetingAudioSourceMode.capturesSystemAudio {
            permissionPill(granted: viewModel.screenRecordingGranted)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 10))
                Text("Not needed")
                    .font(DesignSystem.Typography.micro)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.secondary.opacity(0.1))
            )
        }
    }

    @ViewBuilder
    private func modelStatusPill(_ status: SettingsViewModel.LocalModelStatus) -> some View {
        let (icon, text, color): (String, String, Color) = switch status {
        case .unknown:
            ("questionmark.circle.fill", "Unknown", .secondary)
        case .checking:
            ("clock.fill", "Checking", DesignSystem.Colors.warningAmber)
        case .ready:
            ("checkmark.circle.fill", "Ready", DesignSystem.Colors.successGreen)
        case .notLoaded:
            // The model is on disk and will lazy-load on first use; this is a
            // healthy idle state, not an error. Earlier copy ("Not Loaded"
            // with a pause icon) read as broken and prompted users to hit
            // Repair to "fix" something that wasn't actually broken.
            ("checkmark.circle.fill", "Installed", DesignSystem.Colors.successGreen)
        case .notDownloaded:
            ("arrow.down.circle.fill", "Not Downloaded", DesignSystem.Colors.errorRed)
        case .preparing:
            ("gearshape.fill", "Preparing", DesignSystem.Colors.warningAmber)
        case .repairing:
            ("wrench.and.screwdriver.fill", "Repairing", DesignSystem.Colors.warningAmber)
        case .failed:
            ("xmark.circle.fill", "Failed", DesignSystem.Colors.errorRed)
        }

        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10))
            Text(text)
                .font(DesignSystem.Typography.micro)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(color.opacity(0.12))
        )
    }

    private func modelStatusHelp(_ status: SettingsViewModel.LocalModelStatus) -> String {
        switch status {
        case .unknown:
            "Model status has not been checked yet."
        case .checking:
            "Checking whether the model is available on this Mac."
        case .ready:
            "Model is loaded in memory and ready to use."
        case .notLoaded:
            "Model files are installed locally. The model will load when selected or used."
        case .notDownloaded:
            "Model files are missing and must be downloaded before use."
        case .preparing:
            "Model is being prepared for this Mac."
        case .repairing:
            "Model setup is currently running."
        case .failed:
            "The last model setup attempt failed."
        }
    }

    @ViewBuilder
    private var microphonePermissionActionButton: some View {
        if viewModel.microphoneStatus == .notDetermined {
            permissionLink("Allow") {
                viewModel.requestMicrophoneAccess()
            }
        } else {
            permissionLink("Settings") {
                viewModel.openMicrophoneSystemSettings()
            }
        }
    }

    private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SettingsMicrophoneHeader<Controls: View>: View {
    let microphoneGranted: Bool
    let statusText: String
    @ViewBuilder var controls: () -> Controls

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DesignSystem.Spacing.md) {
                    heading
                    Spacer(minLength: DesignSystem.Spacing.md)
                    controls()
                }
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
                    heading
                    controls()
                }
            }
            Text(statusText)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var heading: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Image(systemName: "mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(DesignSystem.Colors.accent)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(DesignSystem.Colors.accent.opacity(0.12))
                )
                .accessibilityHidden(true)
            Text("Microphone")
                .font(DesignSystem.Typography.body.weight(.semibold))
            SettingsStatusChip(
                status: microphoneGranted ? .ok : .required,
                label: microphoneGranted ? "Granted" : "Permission required"
            )
        }
        .fixedSize()
    }
}

/// Changes the arrangement without remounting the search field, so resizing
/// preserves its focus and does not run its initial-focus blocker again.
struct SettingsHeaderLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let layout = arrangement(for: proposal.width, subviews: subviews)
        var layoutCache = layout.makeCache(subviews: subviews)
        return layout.sizeThatFits(proposal: proposal, subviews: subviews, cache: &layoutCache)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrangement(for: bounds.width, subviews: subviews)
        var layoutCache = layout.makeCache(subviews: subviews)
        layout.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &layoutCache)
    }

    private func arrangement(for width: CGFloat?, subviews: Subviews) -> AnyLayout {
        let row = AnyLayout(HStackLayout(spacing: DesignSystem.Spacing.md))
        var rowCache = row.makeCache(subviews: subviews)
        let minimum = row.sizeThatFits(
            proposal: ProposedViewSize(width: 0, height: nil), subviews: subviews, cache: &rowCache
        )
        if let width, width < minimum.width {
            return AnyLayout(VStackLayout(alignment: .leading, spacing: DesignSystem.Spacing.sm))
        }
        return row
    }
}
