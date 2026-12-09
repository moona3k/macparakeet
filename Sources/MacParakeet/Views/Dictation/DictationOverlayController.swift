import AppKit
import MacParakeetCore
import SwiftUI

// MARK: - Mouse Tracking

/// NSView overlay that detects mouse hover and position via NSTrackingArea with `.activeAlways`.
/// Required because `.help()`, `.onHover`, and standard tracking options
/// all fail on non-activating NSPanel. See CLAUDE.md Known Pitfalls.
private final class MouseTrackingView: NSView {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    var onMoved: ((NSPoint) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        onEnter?()
        onMoved?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) { onExit?() }

    override func mouseMoved(with event: NSEvent) {
        onMoved?(convert(event.locationInWindow, from: nil))
    }

    // Pass all clicks through to SwiftUI content below
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Clickable Non-Activating Panel

/// NSPanel subclass that allows SwiftUI buttons to receive clicks while
/// remaining non-activating (won't steal focus on `orderFront`).
/// Without `canBecomeKey = true`, buttons inside a `.nonactivatingPanel`
/// are unresponsive because the panel never becomes key window.
private final class ClickablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
protocol DictationOverlayControlling: AnyObject {
    func show()
    func hide()
    func resignKeyWindow()
    func reposition()
}

extension DictationOverlayControlling {
    func reposition() {}
}

extension NSPanel {
    /// Centers the panel on the user's chosen dictation edge of the main screen.
    /// Resizes the panel (side edges use a different shape), then parks it.
    func moveToDictationOverlayPosition(placement: DictationOverlayPlacement, size: CGSize) {
        if frame.size != size {
            setContentSize(size)
        }
        moveToDictationOverlayPosition(placement: placement)
    }

    func moveToDictationOverlayPosition(placement: DictationOverlayPlacement) {
        guard let screen = NSScreen.main else { return }
        let usable = DictationOverlayLayout.usableFrame(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            topInset: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
        )
        setFrameOrigin(
            DictationOverlayLayout.origin(in: usable, panelSize: frame.size, placement: placement)
        )
    }
}

// MARK: - Overlay Controller

/// Manages the floating dictation overlay panel.
/// Non-activating NSPanel that never steals focus from the active app.
@MainActor
final class DictationOverlayController: DictationOverlayControlling {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<DictationOverlayView>?
    private var trackingView: MouseTrackingView?

    private let overlayViewModel: DictationOverlayViewModel

    /// Bottom/Top stack outward from the pill; Left/Right put the readout and
    /// tooltips beside a vertical pill, so they need a wide, shorter panel.
    private static func panelSize(for placement: DictationOverlayPlacement) -> CGSize {
        placement.isVertical ? CGSize(width: 360, height: 240) : CGSize(width: 300, height: 160)
    }

    init(viewModel: DictationOverlayViewModel) {
        self.overlayViewModel = viewModel
    }

    func show() {
        if panel != nil { return }

        let placement = DictationOverlayPlacement.current()
        overlayViewModel.placement = placement
        let view = DictationOverlayView(viewModel: overlayViewModel)
        // No `.tint(...)` here — the overlay's controls are all custom-drawn,
        // so cascading the brand accent has no visible effect, and the typed
        // property `hostingView: NSHostingView<DictationOverlayView>` would
        // need widening to accept a `ModifiedContent<...>` payload.
        let hosting = NSHostingView(rootView: view)

        // Start with generous size — SwiftUI content sizes itself, panel background is clear
        let panelSize = Self.panelSize(for: placement)
        hosting.frame = NSRect(origin: .zero, size: panelSize)

        let panel = ClickablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // SwiftUI handles shadows; system shadow creates visible outline
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting

        // Mouse tracking overlay for hover tooltips
        let tracker = MouseTrackingView(frame: hosting.bounds)
        tracker.autoresizingMask = [.width, .height]
        tracker.onEnter = { [weak self] in self?.overlayViewModel.isHovered = true }
        tracker.onExit = { [weak self] in
            self?.overlayViewModel.isHovered = false
            self?.overlayViewModel.hoverTooltip = nil
        }
        tracker.onMoved = { [weak self] point in
            self?.updateHoverTooltip(at: point, in: hosting.bounds)
        }
        hosting.addSubview(tracker)
        trackingView = tracker

        panel.moveToDictationOverlayPosition(placement: placement)

        panel.orderFront(nil)
        self.panel = panel
        self.hostingView = hosting
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        hostingView = nil
        trackingView = nil
    }

    func reposition() {
        guard let panel else { return }
        let placement = DictationOverlayPlacement.current()
        overlayViewModel.placement = placement
        panel.moveToDictationOverlayPosition(placement: placement, size: Self.panelSize(for: placement))
    }

    /// Resign key window so CGEvent paste targets the user's app, not the overlay panel.
    /// Call this before any simulated Cmd+V when the overlay was clicked (e.g. Undo, Stop button).
    func resignKeyWindow() {
        panel?.resignKey()
    }

    /// Determine which element the cursor is over and update the tooltip.
    /// The pill is centered in the panel. Left zone = cancel, right zone = stop.
    private func updateHoverTooltip(at point: NSPoint, in bounds: NSRect) {
        guard case .recording = overlayViewModel.state,
              overlayViewModel.recordingMode == .persistent else {
            // No hover tooltips in hold-to-talk (no buttons), ready, cancelled, processing, success, noSpeech, or error states
            overlayViewModel.hoverTooltip = nil
            return
        }

        let placement = overlayViewModel.placement
        // Command recording is a wide horizontal text card even on a side
        // edge, so the vertical pill math below does not fit it.
        if placement.isVertical, overlayViewModel.sessionKind == .command {
            overlayViewModel.hoverTooltip = nil
            return
        }
        // Dictation persistent recording: 7pt side inset + 22 cancel + 12 + 36
        // timer + 12 + 64 waveform + 12 + 23 stop + 7 ≈ 195. On a side edge the
        // pill runs top to bottom: 7 + 22 + 10 + 18 + 10 + 64 + 10 + 23 + 7 ≈ 171.
        // Must stay in sync with `DictationOverlayView` recording padding or
        // hover zones drift. Command persistent recording is a wider text card;
        // this 195/36 math is the same pre-existing approximation (was 210/45)
        // and is not claimed to fit that layout.
        let pillLength: CGFloat =
            placement.isVertical
            ? DictationOverlayView.verticalRecordingPillLength
            : 195
        if placement.isVertical {
            let band = DictationOverlayLayout.edgeRect(
                length: bounds.height,
                depth: DictationOverlayView.verticalPillBandDepth,
                panelSize: bounds.size,
                placement: placement
            )
            guard band.contains(point) else {
                overlayViewModel.hoverTooltip = nil
                return
            }
        }
        let along = DictationOverlayLayout.distanceAlongPill(
            from: point,
            pillLength: pillLength,
            panelSize: bounds.size,
            placement: placement
        )

        if along >= 0 && along < 36 {
            overlayViewModel.hoverTooltip = "Cancel (Esc)"
        } else if along > pillLength - 36 && along <= pillLength {
            if overlayViewModel.sessionKind == .command {
                overlayViewModel.hoverTooltip = "Stop & apply (Fn+Control)"
            } else {
                let trigger = HotkeyTrigger.current
                overlayViewModel.hoverTooltip = trigger.isDisabled
                    ? "Stop & paste"
                    : "Stop & paste (\(trigger.displayName))"
            }
        } else {
            overlayViewModel.hoverTooltip = nil
        }
    }
}

/// ViewModel for the dictation overlay
@MainActor
@Observable
final class DictationOverlayViewModel {
    enum SessionKind {
        case dictation
        case command
    }

    enum OverlayState {
        case ready
        case recording
        case cancelled(timeRemaining: Double)
        case processing
        /// Post-STT LLM refinement beat. Visually distinct from `.processing`
        /// so users can see their transcript is being polished by the AI
        /// formatter before the checkmark lands. Only entered when the
        /// formatter is enabled and actually about to run.
        case formatting
        case success
        case noSpeech
        case error(String)
    }

    enum ProcessingLoadCaption: Equatable {
        case preparing
        case preparingExtended
        /// Cohere's one-time, per-launch Core ML graph specialization (~2 min on
        /// the GPU path). Shown when a dictation is triggered before the launch
        /// warm-up has finished, so the wait reads as setup, not a hang.
        case optimizing
        case optimizingExtended
        case failed
    }

    var state: OverlayState = .recording
    var sessionKind: SessionKind = .dictation
    var recordingMode: FnKeyStateMachine.RecordingMode = .persistent
    var audioLevel: Float = 0.0
    var recordingElapsedSeconds: Int = 0
    var isHovered: Bool = false
    var hoverTooltip: String?
    var processingMessage: String?
    var busyProcessingMessage: String?
    var processingLoadCaption: ProcessingLoadCaption?
    var liveTranscript: String = ""
    var previewTextSize: DictationPreviewTextSize = .medium
    var placement: DictationOverlayPlacement = .bottom
    var anchorsToTop: Bool { placement.anchorsToTop }
    var commandPromptText: String = "Speak your command..."
    var commandSelectedText: String = ""

    var onCancel: (() -> Void)?
    var onStop: (() -> Void)?
    var onUndo: (() -> Void)?
    var onDismiss: (() -> Void)?

    /// Cancel countdown value (separate from state enum to avoid view reconstruction jank).
    var cancelTimeRemaining: Double = 5.0
    var cancelCountdownDuration: Double = 5.0

    private var timerTask: Task<Void, Never>?
    private var busyMessageTask: Task<Void, Never>?

    var visibleProcessingMessage: String? {
        busyProcessingMessage ?? processingMessage
    }

    func startTimer() {
        recordingElapsedSeconds = 0
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                guard let self else { break }
                self.recordingElapsedSeconds += 1
            }
        }
    }

    func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    func showBusyProcessingHint() {
        busyProcessingMessage = "Still transcribing..."
        busyMessageTask?.cancel()
        busyMessageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            self?.busyProcessingMessage = nil
        }
    }

    /// Resume timer without resetting elapsed time (used after undo cancel)
    func resumeTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { break }
                guard let self else { break }
                self.recordingElapsedSeconds += 1
            }
        }
    }

    var formattedElapsed: String {
        let minutes = recordingElapsedSeconds / 60
        let seconds = recordingElapsedSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    var commandSelectedCharacterCount: Int {
        commandSelectedText.count
    }

    var commandSelectedPreview: String {
        let compact = commandSelectedText.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if compact.count <= 50 { return compact }
        return String(compact.prefix(47)) + "..."
    }

    /// Stable key for animating pill size transitions between states
    var pillStateKey: String {
        switch state {
        case .ready: return "ready"
        case .recording:
            if sessionKind == .command {
                return recordingMode == .holdToTalk ? "commandHoldToTalk" : "commandRecording"
            }
            return recordingMode == .holdToTalk ? "holdToTalk" : "recording"
        case .cancelled: return "cancelled"
        case .processing:
            let messageSuffix = visibleProcessingMessage == nil ? "" : "Message"
            return sessionKind == .command ? "commandProcessing\(messageSuffix)" : "processing\(messageSuffix)"
        case .formatting:
            return sessionKind == .command ? "commandFormatting" : "formatting"
        case .success: return "success"
        case .noSpeech:
            return sessionKind == .command ? "commandNoSpeech" : "noSpeech"
        case .error: return "error"
        }
    }
}
