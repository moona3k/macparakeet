import SwiftUI
import UniformTypeIdentifiers
import MacParakeetCore
import MacParakeetViewModels

struct TranscribeView: View {
    @Bindable var viewModel: TranscriptionViewModel
    var chatViewModel: TranscriptChatViewModel
    @Bindable var promptResultsViewModel: PromptResultsViewModel
    @Bindable var promptsViewModel: PromptsViewModel
    @Bindable var meetingPillViewModel: MeetingRecordingPillViewModel
    @Bindable var meetingsWorkspaceViewModel: MeetingsWorkspaceViewModel
    var meetingPermissionState: MeetingRecordingTile.PermissionState = .ready(sourceMode: .microphoneAndSystem)
    @Binding var showingProgressDetail: Bool
    var onRecordMeeting: () -> Void
    var onPauseToggleMeeting: (() -> Void)? = nil
    var onRefreshPermissions: () -> Void = {}
    @State private var showCancelConfirmation = false
    @State private var aiFormatterWarningMessage: String?
    @AppStorage(UserDefaultsAppRuntimePreferences.speakerDiarizationKey)
    private var speakerDetectionEnabled = UserDefaultsAppRuntimePreferences.defaultSpeakerDiarizationEnabled

    /// Fixed footer attribution. Previously rotated through 19 randomly-picked
    /// quotes per view init; pinned to a single quote until the rotation
    /// system has a clear product role.
    ///
    /// Typed as `LocalizedStringKey` so `Text(_:)` uses the localization-aware
    /// initializer rather than the raw `String` overload.
    private static let inspirationQuote: LocalizedStringKey = "Be the change you wish to see in the world."

    private enum PipelineStep: CaseIterable {
        case download
        case convert
        case transcribe

        var title: String {
            switch self {
            case .download:
                return "Fetch"
            case .convert:
                return "Normalize"
            case .transcribe:
                return "Transcribe"
            }
        }

        var icon: String {
            switch self {
            case .download:
                return "arrow.down.circle"
            case .convert:
                return "waveform.path.ecg"
            case .transcribe:
                return "waveform"
            }
        }
    }

    private enum PipelineStepState {
        case pending
        case active
        case complete
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if viewModel.isTranscribing {
                    transcribingView
                } else {
                    dropZoneView
                }
            }

            if let warning = aiFormatterWarningMessage {
                warningBanner(warning)
                    .padding(.horizontal, DesignSystem.Spacing.xl)
                    .padding(.bottom, DesignSystem.Spacing.md)
            }

            // Bottom bar now rendered globally in MainWindowView
        }
        .onAppear {
            onRefreshPermissions()
        }
        .onChange(of: viewModel.isTranscribing) { _, isTranscribing in
            if isTranscribing {
                aiFormatterWarningMessage = nil
            }
            if !isTranscribing {
                showingProgressDetail = false
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .macParakeetAIFormatterWarning)
                .receive(on: RunLoop.main)
        ) { notification in
            guard let source = notification.userInfo?["source"] as? String, source == "transcription" else {
                return
            }
            if let message = notification.userInfo?["message"] as? String {
                aiFormatterWarningMessage = message
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            onRefreshPermissions()
        }
        .sheet(item: audioTrackSelectionBinding) { request in
            AudioTrackSelectionSheet(
                request: request,
                onSelect: { viewModel.selectAudioTrack(ordinal: $0) },
                onCancel: { viewModel.cancelAudioTrackSelection() }
            )
        }
    }

    private var audioTrackSelectionBinding: Binding<TranscriptionViewModel.AudioTrackSelectionRequest?> {
        Binding(
            get: { viewModel.pendingAudioTrackSelection },
            set: { request in
                if request == nil {
                    viewModel.cancelAudioTrackSelection()
                }
            }
        )
    }

    // MARK: - Drop Zone (Portal)

    private var dropZoneView: some View {
        VStack(spacing: 0) {
            // Centered two-card layout
            VStack(spacing: 0) {
                Spacer()

                VStack(spacing: DesignSystem.Spacing.xl) {
                    VStack(spacing: DesignSystem.Spacing.md) {
                        HStack(alignment: .top, spacing: DesignSystem.Spacing.lg) {
                            youTubeCard
                            PortalDropZone(
                                isDragging: $viewModel.isDragging,
                                onDrop: { drop in
                                    guard
                                        viewModel.transcribeFiles(
                                            urls: drop.urls, source: .dragDrop,
                                            importedRecordingsFolder: drop.importedRecordingsFolder)
                                    else { return false }
                                    SoundManager.shared.play(.fileDropped)
                                    return true
                                },
                                onImportFailure: { failure in
                                    switch failure {
                                    case .importFailed:
                                        viewModel.setError(message: "Could not import the dropped recording.")
                                    case .busy:
                                        viewModel.setError(
                                            message: "Another transcription started first. "
                                                + "Drop the recording again when it finishes.")
                                    }
                                },
                                onBrowse: { openFilePicker() }
                            )
                        }

                        if speakerDetectionEnabled {
                            NextRunSpeakerCountMenu(selection: $viewModel.nextRunSpeakerSelection)
                        }
                    }
                    .padding(.horizontal, DesignSystem.Spacing.xl)

                    if AppFeatures.meetingRecordingEnabled {
                        MeetingRecordingTile(
                            viewModel: meetingPillViewModel,
                            permissionState: meetingPermissionState,
                            onTap: onRecordMeeting,
                            onPauseToggle: onPauseToggleMeeting
                        )
                        .padding(.horizontal, DesignSystem.Spacing.xl)

                    }

                    // Error banner
                    if let error = viewModel.errorMessage {
                        errorBanner(error)
                            .padding(.horizontal, DesignSystem.Spacing.xl)
                    }

                    Text(Self.inspirationQuote)
                        .font(DesignSystem.Typography.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - YouTube Card

    private var youTubeCard: some View {
        ZStack {
            // Card background — matches PortalDropZone styling
            RoundedRectangle(cornerRadius: DesignSystem.Layout.dropZoneCornerRadius)
                .fill(DesignSystem.Colors.surfaceElevated)
                .cardShadow(DesignSystem.Shadows.cardRest)

            VStack(spacing: DesignSystem.Spacing.md) {
                // Platform orbit hero — slowly rotating constellation that blooms
                // the matched platform to focus as a link is pasted.
                MediaPlatformOrbitView(matched: recognizedURLPlatform)
                    .frame(width: 118, height: 118)
                    .accessibilityHidden(true)

                Text(urlCardTitle)
                    .font(DesignSystem.Typography.pageTitle)
                    .contentTransition(.opacity)
                    // Key on the platform enum, not the LocalizedStringKey title:
                    // it changes in lockstep with the title but is a reliable
                    // Equatable change-signal (LSK equality is opaque/interpolated).
                    .animation(.easeInOut(duration: 0.2), value: recognizedURLPlatform)

                // URL input row
                HStack(spacing: DesignSystem.Spacing.sm) {
                    HStack(spacing: 8) {
                        Image(systemName: viewModel.isValidURL ? "checkmark.circle.fill" : "link")
                            .font(.system(size: 14))
                            .foregroundStyle(viewModel.isValidURL ? DesignSystem.Colors.successGreen : .secondary)
                            .contentTransition(.symbolEffect(.replace))

                        TextField("Paste any video or podcast link", text: $viewModel.urlInput)
                            .textFieldStyle(.plain)
                            .font(DesignSystem.Typography.body)
                            .onSubmit {
                                if viewModel.isValidURL {
                                    viewModel.transcribeURL()
                                }
                            }

                        Button {
                            if let clip = NSPasteboard.general.string(forType: .string) {
                                viewModel.urlInput = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Text("Paste")
                                .font(DesignSystem.Typography.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule()
                                        .fill(DesignSystem.Colors.cardBackground)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Paste from clipboard")
                        .accessibilityLabel("Paste URL from clipboard")
                        .accessibilityHint("Pastes clipboard text into the link field")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                            .fill(DesignSystem.Colors.cardBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                            .strokeBorder(
                                viewModel.isValidURL ? DesignSystem.Colors.successGreen.opacity(0.35) : DesignSystem.Colors.border,
                                lineWidth: 0.8
                            )
                    )

                    Button {
                        viewModel.transcribeURL()
                    } label: {
                        Label("Transcribe", systemImage: "arrow.right")
                            .font(DesignSystem.Typography.caption.weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.onAccent)
                            .lineLimit(1)
                            .layoutPriority(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: DesignSystem.Layout.buttonCornerRadius)
                                    .fill(viewModel.isValidURL ? DesignSystem.Colors.accent : DesignSystem.Colors.accent.opacity(0.35))
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!viewModel.isValidURL)
                    .accessibilityLabel("Start transcription")
                    .accessibilityHint("Starts transcribing the media link")
                }
                .padding(.horizontal, DesignSystem.Spacing.md)

                Text(urlCardCaption)
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, DesignSystem.Spacing.md)
                    .animation(.easeInOut(duration: 0.2), value: urlCardCaption)
            }
            .padding(.vertical, DesignSystem.Spacing.xl)
        }
        .frame(minHeight: 220)
    }

    /// The platform recognized from the current URL draft (drives the orbit hero).
    private var recognizedURLPlatform: MediaPlatform? {
        MediaPlatform.recognize(viewModel.urlInput)
    }

    /// Mirrors the brand glyph and `urlCardCaption`: once a link is recognized the
    /// heading names the platform ("Transcribe TikTok"), so logo, title, and caption
    /// move together. Falls back to the general invitation while idle or on an
    /// unrecognized (but still transcribable) link.
    private var urlCardTitle: LocalizedStringKey {
        if let platform = recognizedURLPlatform {
            return "Transcribe \(platform.displayName)"
        }
        return "Transcribe YouTube & more"
    }

    /// Reactive helper copy beneath the link field: confirms a recognized link,
    /// acknowledges any other link, or lists what's supported while idle.
    private var urlCardCaption: String {
        if let platform = recognizedURLPlatform {
            let kind = platform.isAudioFirst ? "audio" : "video"
            return "Ready to transcribe this \(platform.displayName) \(kind), on your Mac."
        }
        if viewModel.isValidURL {
            return "Ready to transcribe this link, entirely on your Mac."
        }
        return "YouTube, X, Vimeo, TikTok, Instagram, Facebook, podcasts, and more — transcribed on your Mac."
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
            HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                Text(truncateErrorMessage(error))
                    .font(DesignSystem.Typography.caption)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    // Prefer the rich diagnostic (link + app version) when the
                    // failure came from the URL lane; fall back to the headline.
                    NSPasteboard.general.setString(viewModel.errorDetail ?? error, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .help("Copy full error details")
                Button {
                    viewModel.clearError()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
            }
            .foregroundStyle(DesignSystem.Colors.errorRed)

            Text("Click copy icon for full error details. Report persistent issues via **Feedback** in the sidebar.")
                .font(DesignSystem.Typography.micro)
                .foregroundStyle(DesignSystem.Colors.textTertiary)
        }
        .padding(DesignSystem.Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.errorRed.opacity(0.08))
        )
    }

    private func warningBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(DesignSystem.Colors.warningAmber)
            Text(message)
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(DesignSystem.Colors.textSecondary)
                .lineLimit(2)
            Spacer()
            Button {
                aiFormatterWarningMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(DesignSystem.Spacing.md)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                .fill(DesignSystem.Colors.warningAmber.opacity(0.12))
        )
    }

    // MARK: - Transcribing

    private var isDownloadPhase: Bool {
        viewModel.progressPhase == .downloading
    }

    private var transcribingView: some View {
        VStack(spacing: DesignSystem.Spacing.lg) {
            Spacer()

            VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
                HStack(spacing: DesignSystem.Spacing.md) {
                    ZStack {
                        Image(systemName: phaseSymbol)
                            .font(.system(size: 17, weight: .light))
                            .foregroundStyle(DesignSystem.Colors.accent.opacity(0.25))
                            .contentTransition(.symbolEffect(.replace))

                        SpinnerRingView(size: 46, revolutionDuration: isDownloadPhase ? 3.2 : 2.0, tintColor: DesignSystem.Colors.accent)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(viewModel.isDiscoveringFiles ? "Finding recordings" : (viewModel.isBatchActive ? "Batch Transcription In Progress" : "Transcription In Progress"))
                            .font(DesignSystem.Typography.sectionTitle)
                        if !viewModel.transcribingFileName.isEmpty {
                            Text(viewModel.transcribingFileName)
                                .font(DesignSystem.Typography.bodySmall)
                                .foregroundStyle(.primary.opacity(0.7))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if viewModel.isBatchActive {
                            Text(viewModel.batchStatusHeadline)
                                .font(DesignSystem.Typography.caption.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.accent)
                        }
                        Text(viewModel.progressHeadline)
                            .font(DesignSystem.Typography.bodySmall)
                            .foregroundStyle(.secondary)

                        if let subline = viewModel.progressSubline {
                            Text(subline)
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Spacer()
                }

                phaseTimeline

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                    HStack {
                        Text(viewModel.progress.isEmpty ? "Preparing..." : viewModel.progress)
                            .font(DesignSystem.Typography.caption)
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .animation(.easeInOut(duration: 0.25), value: viewModel.progress)
                        Spacer()
                        if let fraction = viewModel.transcriptionProgress {
                            Text("\(Int((fraction * 100).rounded()))%")
                                .font(DesignSystem.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let fraction = viewModel.transcriptionProgress {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .tint(DesignSystem.Colors.accent)
                            .animation(.easeInOut(duration: 0.2), value: fraction)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(DesignSystem.Colors.accent)
                    }
                }

                Text(viewModel.isBatchActive
                    ? "Processing one file at a time on this Mac. Completed transcripts appear in your Library as they finish."
                    : "Processing remains local to this Mac. You can keep working while this runs.")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(.tertiary)

                Button(viewModel.isDiscoveringFiles ? "Cancel" : (viewModel.isBatchActive ? "Cancel All" : "Cancel Transcription"), role: .destructive) {
                    if viewModel.isDiscoveringFiles {
                        viewModel.cancelTranscription()
                    } else {
                        showCancelConfirmation = true
                    }
                }
                .parakeetAction(.destructive)
                .padding(.top, DesignSystem.Spacing.sm)
                .alert(
                    viewModel.isBatchActive ? "Cancel All Transcriptions?" : "Cancel Transcription?",
                    isPresented: $showCancelConfirmation
                ) {
                    Button(viewModel.isBatchActive ? "Cancel All" : "Cancel Transcription", role: .destructive) {
                        if viewModel.isBatchActive {
                            viewModel.cancelBatch()
                        } else {
                            viewModel.cancelTranscription()
                        }
                    }
                    Button("Continue", role: .cancel) {}
                } message: {
                    Text(viewModel.isBatchActive
                        ? "This stops the remaining files in the batch. Files already transcribed are kept in your Library."
                        : "This will stop the current transcription. Any progress will be lost.")
                }
            }
            .padding(DesignSystem.Spacing.lg)
            .frame(maxWidth: 620)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
                    .fill(DesignSystem.Colors.cardBackground)
                    .cardShadow(DesignSystem.Shadows.cardRest)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignSystem.Layout.cardCornerRadius)
                    .strokeBorder(DesignSystem.Colors.border.opacity(0.7), lineWidth: 0.5)
            )
            .padding(.horizontal, DesignSystem.Spacing.lg)

            Spacer()
        }
    }

    // MARK: - Helpers

    private var phaseSymbol: String {
        switch viewModel.progressPhase {
        case .preparing:
            return "hourglass"
        case .downloading:
            return "arrow.down.circle"
        case .converting:
            return "waveform.path.ecg"
        case .preparingSpeechModel:
            return "cpu"
        case .transcribing:
            return "waveform"
        case .identifyingSpeakers:
            return "person.2"
        case .finalizing:
            return "checkmark.circle"
        }
    }

    private var pipelineSteps: [PipelineStep] {
        switch viewModel.sourceKind {
        case .youtubeURL, .podcastURL:
            return [.download, .convert, .transcribe]
        case .localFile:
            return [.convert, .transcribe]
        }
    }

    private var activePipelineStep: PipelineStep? {
        switch viewModel.progressPhase {
        case .preparing:
            return nil
        case .downloading:
            return .download
        case .converting:
            return .convert
        case .preparingSpeechModel, .transcribing, .identifyingSpeakers, .finalizing:
            return .transcribe
        }
    }

    private var phaseTimeline: some View {
        HStack(spacing: 0) {
            ForEach(Array(pipelineSteps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 8) {
                    phaseNode(step: step, state: pipelineStepState(for: step))
                    if index < pipelineSteps.count - 1 {
                        Capsule()
                            .fill(connectorColor(before: step))
                            .frame(width: 32, height: 2)
                    }
                }
            }
        }
    }

    private func phaseNode(step: PipelineStep, state: PipelineStepState) -> some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(nodeFillColor(for: state))
                    .frame(width: 24, height: 24)
                if state == .complete {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(DesignSystem.Colors.onAccent)
                } else {
                    Image(systemName: step.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(nodeIconColor(for: state))
                }
            }
            Text(step.title)
                .font(DesignSystem.Typography.micro)
                .foregroundStyle(state == .pending ? .tertiary : .secondary)
        }
        .frame(width: 84)
    }

    private func pipelineStepState(for step: PipelineStep) -> PipelineStepState {
        guard let activePipelineStep else {
            return .pending
        }
        guard let stepIndex = pipelineSteps.firstIndex(of: step),
              let activeIndex = pipelineSteps.firstIndex(of: activePipelineStep) else {
            return .pending
        }
        if stepIndex < activeIndex { return .complete }
        if stepIndex == activeIndex { return .active }
        return .pending
    }

    private func nodeFillColor(for state: PipelineStepState) -> Color {
        switch state {
        case .pending:
            return DesignSystem.Colors.surfaceElevated
        case .active:
            return DesignSystem.Colors.accent.opacity(0.2)
        case .complete:
            return DesignSystem.Colors.accent
        }
    }

    private func nodeIconColor(for state: PipelineStepState) -> Color {
        switch state {
        case .pending:
            return .secondary
        case .active:
            return DesignSystem.Colors.accent
        case .complete:
            return DesignSystem.Colors.onAccent
        }
    }

    private func connectorColor(before step: PipelineStep) -> Color {
        switch pipelineStepState(for: step) {
        case .complete, .active:
            return DesignSystem.Colors.accent.opacity(0.35)
        case .pending:
            return DesignSystem.Colors.border
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "Choose one or more audio/video files, or a folder, to transcribe."
        panel.allowedContentTypes = AudioFileConverter.supportedExtensions.compactMap {
            UTType(filenameExtension: $0)
        }

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            SoundManager.shared.play(.fileDropped)
            viewModel.transcribeFiles(urls: panel.urls)
        }
    }
}

/// One-run speaker count for the next file or link (#1225). The view model
/// resets it to Auto once that transcription starts.
private struct NextRunSpeakerCountMenu: View {
    @Binding var selection: SpeakerCountSelection

    /// Reaches past automatic detection's eight-speaker limit (ADR-010). Larger
    /// counts are rarely known up front; Re-transcribe and the CLI still accept
    /// the full supported range.
    private static let exactCounts = 1...12

    var body: some View {
        HStack(spacing: DesignSystem.Spacing.sm) {
            Menu {
                Picker("Speakers", selection: $selection) {
                    Text("Auto").tag(SpeakerCountSelection.automatic)
                    Divider()
                    ForEach(Self.exactCounts, id: \.self) { count in
                        Text(count == 1 ? "1 speaker" : "\(count) speakers")
                            .tag(SpeakerCountSelection.exact(count))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label("Speakers: \(valueLabel)", systemImage: "person.2")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Set the speaker count when you know it. Auto detects it.")
            .accessibilityLabel("Speaker count for the next transcription")
            .accessibilityValue(valueLabel)

            if selection.exactCount != nil {
                Text("Applies once, then resets")
                    .font(DesignSystem.Typography.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: selection)
    }

    private var valueLabel: String {
        selection.exactCount.map(String.init) ?? "Auto"
    }
}

private struct AudioTrackSelectionSheet: View {
    let request: TranscriptionViewModel.AudioTrackSelectionRequest
    let onSelect: (Int) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.lg) {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                Label("Choose an audio track", systemImage: "waveform.badge.plus")
                    .font(DesignSystem.Typography.sectionTitle)
                Text(request.fileName)
                    .font(DesignSystem.Typography.bodySmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(
                    request.isBatch
                        ? "This choice will be used for multi-track files in this \(request.fileCount)-file batch."
                        : "Only the selected track will be transcribed."
                )
                .font(DesignSystem.Typography.caption)
                .foregroundStyle(.secondary)
            }

            VStack(spacing: DesignSystem.Spacing.sm) {
                ForEach(request.tracks) { track in
                    Button {
                        onSelect(track.ordinal)
                    } label: {
                        HStack(spacing: DesignSystem.Spacing.md) {
                            Image(systemName: "waveform")
                                .foregroundStyle(DesignSystem.Colors.accent)
                            Text(track.displayName)
                                .font(DesignSystem.Typography.body)
                            Spacer()
                            Image(systemName: "arrow.right")
                                .foregroundStyle(.tertiary)
                        }
                        .padding(DesignSystem.Spacing.md)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: DesignSystem.Layout.rowCornerRadius)
                                .fill(DesignSystem.Colors.surfaceElevated)
                        )
                    }
                    .parakeetAction(.subtle)
                    .accessibilityLabel("Transcribe \(track.displayName)")
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .parakeetAction(.secondary)
            }
        }
        .padding(DesignSystem.Spacing.xl)
        .frame(width: 440)
    }
}
