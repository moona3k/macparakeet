# MacParakeet Spec Index

> Status: **ACTIVE** - Authoritative, current
> Runtime Note: FluidAudio CoreML is the active architecture. Core STT is local; LLM provider use is opt-in and telemetry/crash reporting is opt-out. Discover's default-on launch feed has a separate opt-out in Settings → System → Appearance. Neither setting is a global network switch; see [ADR-002](adr/002-local-only.md) for the external I/O boundaries.

**MacParakeet** is a voice toolkit for macOS with on-device STT and a durable local library. Core capture and transcription work offline after model setup; that is not a promise that the app makes no network requests.

## Spec Documents

| # | Document | Purpose | Status |
|---|----------|---------|--------|
| 00 | [Vision](00-vision.md) | North star, principles, positioning | Active |
| 01 | [Data Model](01-data-model.md) | Database schema, tables, migrations | Active |
| 02 | [Features](02-features.md) | Feature specifications by version | Active |
| 03 | [Architecture](03-architecture.md) | System architecture, component diagram | Active |
| 04 | [UI Patterns](04-ui-patterns.md) | UI components, overlay, settings | Active |
| 05 | [Audio Pipeline](05-audio-pipeline.md) | Audio capture, processing, storage | Active |
| 06 | [STT Engine](06-stt-engine.md) | Parakeet default engine, optional Nemotron/Cohere/WhisperKit engines, scheduler | Active |
| 07 | [Text Processing](07-text-processing.md) | Clean pipeline, custom words, snippets | Active |
| 08 | [Error Handling](08-error-handling.md) | Error philosophy, categories, recovery | Active |
| 09 | [Testing](09-testing.md) | Testing strategy, patterns, guidelines | Active |
| 10 | [Agent Working Method](10-ai-coding-method.md) | Pragmatic agent workflow, spec precedence, plans, tests, and review | Active |
| 11 | [LLM Integration](11-llm-integration.md) | LLM providers, summary, chat, transforms | Implemented (§1 summary superseded by spec/12) |
| 12 | [Processing Layer](12-processing-layer.md) | Versioned prompts, label routing, and multi-summary contract | Active |
| 13 | [Agent Workflows](13-agent-workflows.md) | Future actions, workflows, agents, voice control, App Intents | Draft |
| 14 | [Per-Prompt Inference Settings](14-per-prompt-inference-settings.md) | Version-owned generation settings and effective-setting snapshots | Implemented; shipped in 0.8.0 via [PR #968](https://github.com/moona3k/macparakeet/pull/968) and [PR #961](https://github.com/moona3k/macparakeet/pull/961) |
| 15 | [Shareable Transcript Snapshots](15-shareable-transcripts.md) | Explicit encrypted text sharing, recipient experience, lifecycle, and privacy boundary | Implemented behind a default-off flag; public release pending |

Ask is a default-off development workspace with its shared native/CLI semantics documented
in the [Ask workspace contract](contracts/ask-workspace.md) and governed by
[ADR-034](adr/034-meeting-ask-workspace.md). It is not part of the stable 0.8.10
DMG. Debug app and CLI builds require `--enable-ask-workspace`; release builds
ignore this opt-in. Model and native qualification are required before enabling it.

## Boundary Contracts

[`spec/contracts/`](contracts/) is the canonical home for tested public and
semi-public boundaries such as meeting artifact folders, recovery/retention
safety, and CLI JSON output. Update the matching contract doc and focused tests
when changing one of those surfaces.

[Speaker Voiceprints](contracts/speaker-voiceprints.md) defines the experimental
voice-profile gate, local storage lifecycle and export exclusion. Implementation
behind that gate is separate from accuracy evaluation and official release.

[Share Link and Bundle v1](contracts/share-link-bundle-v1.md) and
[Share Service v1](contracts/share-service-v1.md) define the encrypted
recipient-link, bundle, anonymous owner, lifecycle, and deletion boundaries.
The [Ask workspace contract](contracts/ask-workspace.md) defines independent
conversation ownership, source revisions, run leases, citations, remote
consent, and additive CLI behavior.

[Voice Control](contracts/voice-control.md) defines explicit command capture,
cloud consent, target authority, effect receipts and browser pairing. Its
[capability matrix](../docs/research/2026-09-19-jev-voice-control/release-scope.md)
separates current implementation from the broader research design.

## Design References

### Planned speaker timeline

[Audio Speaker Timeline v1](contracts/audio-speaker-timeline-v1.md) and its
[implementation plan](../docs/plans/2026-09-14-2147-feat-audio-speaker-timeline-plan.md)
define the accepted direction for #836: detected audio turns and playback navigation independent of word timings.
This is planned work, including for Cohere; it does not change current text-alignment capabilities or release status.

### Current design references

- [UI Patterns](04-ui-patterns.md) is the active product UI contract.
- [`docs/brand-identity.md`](../docs/brand-identity.md) is the active runtime
  brand identity reference: canonical parakeet mark, app accent color, sizing,
  and usage rules.
- [`brand-assets/README.md`](../brand-assets/README.md) is the active
  promotional/editorial asset library: recolorable vector mark, Pop palette,
  composition templates, and regenerated PNG exports.
- [`docs/design-overhaul.md`](../docs/design-overhaul.md) is historical design
  context only; do not treat it as the current source of truth when it conflicts
  with the active brand docs or this spec.

## Root Decisions (Locked)

These decisions are final. Do not second-guess them.

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Local STT | Parakeet TDT 0.6B via FluidAudio CoreML/ANE (`v3` standard-path default, `v2` English-only opt-in, `unified` English-only opt-in); locale-aware Korean/Japanese/Chinese/Cantonese onboarding selects WhisperKit when no preferred English language is present; Nemotron 3.5 Beta, WhisperKit, and Cohere Transcribe remain selectable | Parakeet gives the best speed/memory profile for supported languages in the current M4 Pro harness (~81-93x steady RTFx, 115-131 MB peak RSS by build); v2 avoids language auto-detect for English-only use; Unified adds punctuation/capitalization and token-derived timestamps; Nemotron is a fast opt-in Beta path with multilingual and English-only builds; Whisper adds mature broad multilingual coverage locally; Cohere is a larger batch-only accuracy path |
| Database | SQLite via GRDB | Single file, embedded, zero config |
| Platform | macOS 14.2+ (Apple Silicon only) | FluidAudio requires Apple Silicon; Swift 6 language mode (tools-version 5.9) |
| Business model | Current public build free/GPL/unlocked; official paid distribution/support remains possible | Originally $49 one-time (ADR-003), went free with open-source release in v0.5; retained purchase activation plumbing is future-option code |

## Release Channels And Feature Flags

> Canonical release-status block for agents and docs. Update this section when
> release channel framing changes or an `AppFeatures` flag flips.

The published stable app release is **0.8.10**, with bundled CLI **5.1.0**.
The [GitHub release](https://github.com/moona3k/macparakeet/releases/tag/v0.8.10)
was published on October 14, 2026 from `394e630b4af70c814f1176902337a95c99b84f0c`.
The standalone CLI is versioned separately; its published release is
[CLI 5.1.0](https://github.com/moona3k/macparakeet/releases/tag/cli-v5.1.0).
Source reports CLI **5.2.0**, prepared for the next app release; see the
[CLI changelog](../Sources/CLI/CHANGELOG.md). This version includes the
additional activity-reminder trigger value and subsequent fixes. It has not
yet been published as an app bundle or standalone CLI archive.
This revision also adds opt-in **Beta** meeting recording reminders for the next
app release; that feature is absent from the published 0.8.10 DMG. The feature
flag is unconditional, so Release builds of this source include the Beta
setting; it is not a DEBUG-only surface.
**0.9.0** remains reserved for qualified, publicly enabled Jev Voice Control.

| Channel | Status | Notes |
|---------|--------|-------|
| Stable DMG `0.8.10` | Published user-facing release | Includes speaker count before transcription, Unattributed leftovers, transcript find and replace, a second dictation shortcut, exact chord matching, opt-in meeting URL controls, meeting-microphone recovery, bounded live-preview/cleaned-mic memory, and CLI 5.1.0. Apple Intelligence is cleanup-only. See [release notes](../docs/releases/0.8.10/github.md) and the [publication/preparation record](../docs/releases/0.8.10/README.md). |
| Development source | `main` advances beyond the stable download | Since 0.8.10: opt-in Beta meeting recording reminders (default off, Debug and Release builds; no automatic activity-based recording), opt-in dictation URL controls, configurable dictation start/stop sounds, saved-meeting capture settlement and retry, AEC reference lookahead, split-stream YouTube playback, synthetic keyboard-event isolation, knowledge-card recovery, and Settings/vocabulary fixes. The audit reviewed `79cf1ca92` on October 31, before the reminders landed; see the [audit](../docs/audits/2026-10-31-app-cli-parity/README.md). Ask, Voice Control, voice profiles, encrypted share links and in-process MLX remain release-gated. |

Publication metadata and installed version checks do not establish a fresh
notarization, Sparkle-upgrade, hardware-capture, or native-UI qualification.
The [GUI/CLI/agent capability map](../integrations/capabilities.md) records
supported workflows, intentional differences, and remaining parity gaps.

Feature gates in the current source (`Sources/MacParakeetCore/AppFeatures.swift`); an implemented gated surface is not a shipped feature:

| Flag | Value | Release note |
|------|-------|--------------|
| `askWorkspaceEnabled` | `false` | The new cross-recording Ask workspace is experimental. DEBUG builds may opt in with `--enable-ask-workspace`; release builds ignore that argument. Existing transcript and live-meeting chat are separate surfaces. See [contract](contracts/ask-workspace.md). |
| `voiceControlEnabled` | `false` | Explicit Voice Control is implemented on this branch; DEBUG builds may opt in with `--enable-voice-control`. Release builds ignore the argument. Native/browser and speech qualification remain separate gates; see [contract](contracts/voice-control.md). |
| `shareLinksEnabled` | `false` | Encrypted text sharing is implemented but not publicly enabled. DEBUG builds may expose it with `--enable-share-links`; release builds ignore that argument. See the [implementation and release handoff](../docs/share-links-implementation.md). |
| `meetingRecordingEnabled` | `true` | Shipping meeting-recording surface |
| `calendarEnabled` | `true` | Shipping calendar reminders/auto-start; per-user auto-start defaults off |
| `meetingAutoStopEnabled` | `true` | Shipping ADR-023 surface; per-user setting defaults off, so recordings stop manually until the user opts in |
| `meetingCaptureReliabilityEnabled` | `true` | Default-on kill switch for ADR-025 signal-based mic-health monitoring and telemetry; direct source lifecycle recovery is independent |
| `meetingSourceHealthUIEnabled` | `false` | Routine source-health chips/pill glyph/tile mirror stay hidden; actionable recovering, stalled, interrupted, or unavailable warnings bypass this presentation flag on the panel, tile, and floating pill |
| `meetingActivityDetectionEnabled` | `true` | Opt-in Beta prompts for the next app release; included in Release builds of this source, absent from published 0.8.10. Per-user default off; no automatic recording. [Rollout amendment and verification limits](../plans/active/2026-06-14-meeting-activity-detection.md#2026-10-19-amendment-opt-in-beta-runtime) |
| `voiceProfilesEnabled` | `false` | Experimental meeting voice profiles; DEBUG builds may opt in with `--enable-voice-profiles`, but the preference remains off and requires consent plus meeting speaker detection. Release builds ignore that argument. Consent, enrollment, suggestion, manual assignment and administration UI are implemented. Held-out real-meeting evaluation and native workflow qualification remain release gates; see the [contract](contracts/speaker-voiceprints.md) and [release gates](../plans/active/2026-07-03-speaker-voiceprints.md#integration-and-release-gates-2026-09-10). |
| `transformsEnabled` | `true` | Productized Transforms shipping surface |
| `cohereEngineEnabled` | `true` | Settings exposes Cohere Transcribe as an opt-in, downloaded, batch-only local engine with three checkpoints (03-2026, 2.0 Nano, 2.0); no live preview; word timestamps on 2.0 only |
| `meetingVadLiveChunkingEnabled` | `true` | VAD-guided meeting live-preview chunking; final post-stop transcript path unchanged |
| `liveDictationStreamingEnabled` | `true` | Display-only live dictation preview enabled on `main`; final paste remains stop-time transcription |
| `aiFormatterProfilesEnabled` | `false` | App-aware AI Formatter profile code is present, but normal Settings/routing surfaces remain disabled |
| `inProcessLocalLLMEnabled` | `false` | In-process MLX provider/setup code remains developer-gated. The real runtime links only in opt-in `MACPARAKEET_ENABLE_MLX_LOCAL_LLM=1` app builds; developer visibility overrides do not make it available in a build without that runtime |

The 0.8.0 preparation evidence lives in
[the dated QA package](../docs/qa/2026-09-07-0.8.0/README.md). Its results apply to
the candidates named there, not automatically to later merges.

Implementation status is not release verification. Candidate hardware capture,
long-transcript interaction, signed upgrade, and full-suite evidence must be
reported separately; a source/doc review does not establish those gates.

## Architecture Decision Records (ADRs)

All ADRs live in `spec/adr/`. Accepted decisions govern implementation; explicit
amendments supersede older implementation details. Historical, dormant,
partially implemented and proposed portions retain their stated status. An
accepted direction is not proof that every phase is implemented or released.

| ADR | Decision |
|-----|----------|
| [ADR-001](adr/001-parakeet-stt.md) | Parakeet TDT 0.6B-v3 as primary/default STT engine; optional local engines by amendment |
| [ADR-002](adr/002-local-only.md) | Local processing with optional external AI/telemetry surfaces |
| [ADR-003](adr/003-one-time-purchase.md) | Historical one-time purchase pricing; paid official distribution reference |
| [ADR-004](adr/004-deterministic-pipeline.md) | Deterministic text processing pipeline |
| [ADR-005](adr/005-onboarding-first-run.md) | First-run onboarding flow |
| [ADR-006](adr/006-trial-and-license-activation.md) | Dormant trial + license key activation plumbing retained |
| [ADR-007](adr/007-fluidaudio-coreml-migration.md) | FluidAudio CoreML migration (Python elimination) |
| [ADR-008](adr/008-local-llm-runtime-and-model.md) | Local LLM runtime baseline (historical — removed) |
| [ADR-009](adr/009-custom-hotkey.md) | Custom hotkey support (any single key + chord combos) |
| [ADR-010](adr/010-speaker-diarization.md) | Speaker diarization via FluidAudio offline pipeline |
| [ADR-011](adr/011-llm-cloud-and-local-providers.md) | LLM via cloud API keys + optional local providers |
| [ADR-012](adr/012-telemetry-system.md) | Self-hosted telemetry via Cloudflare (Worker + D1) |
| [ADR-013](adr/013-prompt-library-multi-summary.md) | Prompt Library + multi-summary architecture |
| [ADR-014](adr/014-meeting-recording.md) | Meeting recording via ScreenCaptureKit system audio |
| [ADR-015](adr/015-concurrent-dictation-meeting.md) | Concurrent dictation and meeting recording |
| [ADR-016](adr/016-centralized-stt-runtime-scheduler.md) | Centralized STT runtime and two-slot scheduler |
| [ADR-017](adr/017-calendar-meeting-auto-start.md) | Calendar-driven meeting auto-start (Phases 1 + 2 implemented and enabled; Phase 2b per-event skip implemented; Phase 3 proposed) |
| [ADR-018](adr/018-live-meeting-insights-and-ask.md) | Live meeting Ask tab (Insights dropped per amendment; Ask shipped 2026-04-24) |
| [ADR-019](adr/019-crash-resilient-meeting-recording.md) | Crash-resilient meeting recording via fragmented MP4 + session lock files (implemented 2026-04-25) |
| [ADR-020](adr/020-live-meeting-notepad-and-memo-summaries.md) | Live meeting notepad + memo-steered summaries (implemented 2026-04-25) |
| [ADR-021](adr/021-whisperkit-multilingual-stt.md) | WhisperKit as optional multilingual STT engine |
| [ADR-022](adr/022-transforms-system-wide-rewrite.md) | Transforms — system-wide LLM rewrites on selected text (implemented 2026-05-13) |
| [ADR-023](adr/023-activity-based-meeting-auto-stop.md) | Activity-based meeting auto-stop (silence + app-quit signals, veto countdown; Phases A+B enabled, per-user opt-in default off — replaces withdrawn ADR-017 calendar auto-stop) |
| [ADR-024](adr/024-activity-based-meeting-detection.md) | Activity-based meeting reminders (opt-in Beta for the next app release, including Release builds of this source; user default off; auto-recording deferred) |
| [ADR-025](adr/025-meeting-capture-reliability.md) | Meeting capture reliability — direct mic/system lifecycle recovery, actionable warnings, and frame-derived capture reports implemented; signal-inferred mic restart and VAD transcript-gap repair proposed |
| [ADR-026](adr/026-asr-engine-strategy.md) | ASR engine and runtime strategy — local-only reaffirmed; two runtimes (FluidAudio primary, WhisperKit fallback); engines grow as variants not new cards; capability registry required before a new engine family; Apple SpeechTranscriber spike-only |
| [ADR-027](adr/027-product-north-star.md) | Product north star — MacParakeet is the private speech memory of your Mac; Library (search + QA + export) becomes the center of gravity; agent access first-class; ambient capture parked (not rejected); session-based capture stands |
| [ADR-028](adr/028-meeting-echo-cancellation.md) | Offline meeting echo cancellation via derived cleaned-mic artifact |
| [ADR-029](adr/029-encrypted-shareable-transcript-snapshots.md) | Explicit encrypted, expiring transcript-derived snapshots as a hosted export rather than Library sync |
| [ADR-030](adr/030-external-meeting-import.md) | Import external recordings as managed meetings with historical chronology, fresh audio retention, and ordinary recovery |
| [ADR-031](adr/031-timed-transcript-corrections.md) | One effective transcript from immutable automatic evidence plus reversible segment-timed text and speaker corrections |
| [ADR-032](adr/032-llm-task-group-routing.md) | Per-task LLM selection — cleanup/analysis inherit default or pick a general route; Transforms inherit default; specialists not shipped |
| [ADR-033](adr/033-explicit-voice-control.md) | Explicit Voice Control — implemented behind a default-off release flag; native/browser and speech qualification pending |
| [ADR-034](adr/034-meeting-ask-workspace.md) | Independent, source-scoped Ask conversations with revision-bound evidence and a private Pi helper |

The [meeting import v1 contract](contracts/meeting-import-v1.md) defines the shared app/CLI input, ownership, and durable-result boundary.

## Version Roadmap

| Version | Name | Focus | Status |
|---------|------|-------|--------|
| v0.1 | Core MVP | Dictation + transcription + history + settings | **Implemented** |
| v0.2 | Clean Pipeline | Deterministic text processing, custom words, snippets | **Implemented** |
| v0.3 | YouTube & Export | YouTube transcription, export formats | **Implemented** |
| v0.4 | Polish & Launch | Diarization, custom hotkey, non-blocking progress, direct distribution | **Implemented** |
| v0.5 | Data, UI & Prompts | Private dictation, favorites, video player, split-pane detail, library grid, prompt library, multi-summary | **Implemented** |
| v0.6 | Meeting Recording + Multilingual STT + Transforms | System audio + mic capture, concurrent with dictation, local transcription, VAD-guided live-preview chunking, library integration, optional Nemotron Beta and WhisperKit engines, system-wide selected-text rewrites, calendar auto-start | **Implemented** |
| v0.7 | Post-v0.6 polish | Activity-based auto-stop (ADR-023, per-user default off), meeting reliability (ADR-025 Phase A behind a default-on kill switch), activity-based detection groundwork (ADR-024 Phases A+B behind a default-off flag), optional Cohere Transcribe, display-only live dictation transcript preview, meeting echo-cancellation/cleaned-mic artifacts, meeting audio N-day retention, System Default microphone-routing repair, split live/final speech-engine routes, bounded meeting-capture lifecycle, CLI 3.0, developer-gated local MLX groundwork, and follow-up polish | **Implemented** |
| v0.8 | Library, meetings, and transcript workflow | Meeting import and split, timed transcript corrections, live transcription toggle, independent capture-source startup, per-event calendar skip, start-meetings-muted, Microsoft 365/Exchange calendar setup, labels and Library layouts, Seed of Life covers, Clean English “um” stripping, optional preserved discarded dictations, skip-microphone onboarding, AI Formatter default-off with split prompts, optional streaming-cursor insert, China-lab LLM providers, Sonoma encoder off ANE, hold-to-talk restore, Caps Lock+Fn, overlay inset split, DAPT export, CLI 5.1.0 in 0.8.10, and capture/recovery hardening | **Stable download 0.8.10; later source changes, including opt-in Beta reminders, remain unreleased** |

## Version Progress

### v0.1 Core MVP (Implemented)

Dictation + transcription + history + settings. Get audio in, text out, pasted into any app.

- [x] System-wide dictation: Configurable shortcuts for hands-free tap-to-toggle and hold-to-talk
- [x] File transcription: Drag-drop audio/video files
- [x] Compact dark pill overlay with recording timer + waveform
- [x] Persistent idle pill (always-visible, click-to-dictate)
- [x] Auto-paste with clipboard save/restore
- [x] Dictation history (date-grouped, searchable, flat list with bottom bar player)
- [x] Settings (hotkey display, silence auto-stop, storage, permissions)
- [x] Menu bar app with main window
- [x] Basic export (TXT/Markdown/SRT/VTT + copy to clipboard)
- [x] SQLite database (GRDB, dictations + transcriptions + substring search)
- [x] CLI tool (`macparakeet-cli transcribe`, `history`, `health`, `models`, `vocab`)
- [x] Automated test suite exists; current-run results belong in verification evidence, not this historical feature checklist

### v0.2 Clean Pipeline (Implemented)

- [x] Clean text pipeline (deterministic: fillers, custom words, snippets)
- [x] Custom words & snippets management UI
- [x] CLI commands (`macparakeet-cli vocab process/words/snippets` + `macparakeet-cli models status/warm-up/repair`)
- [x] In-app feedback form (Feedback sidebar item → Cloudflare Worker → GitHub Issues on `moona3k/macparakeet`)

### v0.3 YouTube & Export (Implemented)

- [x] YouTube URL transcription (yt-dlp + Parakeet)
- [x] Exports: TXT, Markdown, SRT, VTT (one-click to Downloads)
- [x] Full export (.docx, .pdf, .json)

### v0.4 Polish & Launch (Implemented)

- [x] Speaker diarization CLI preview (FluidAudio offline pipeline, ADR-010)
- [x] Speaker diarization GUI (summary panel + inline rename)
- [x] Custom hotkey support (any single key + chord combos, ADR-009)
- [x] Sparkle auto-updates
- [x] LLM provider integration (cloud API keys, summary + chat, ADR-011)
- [x] Private dictation mode
- [x] Newline escape in text snippets
- [x] Menu bar drag-and-drop
- [x] Hide dictation pill toggle
- [x] Voice stats dashboard
- [x] UI polish (toggles, sidebar sections, copy improvements)
- [x] Non-blocking transcription progress (bottom bar UX)
- [x] Distribution: Notarized DMG via macparakeet.com/R2, Sparkle auto-updates

### v0.5 Data, UI & Prompts (Implemented)

- [x] Private dictation mode (hidden flag, excluded from history)
- [x] Word count caching for voice stats dashboard
- [x] Multi-conversation chat per transcription (migrated from single chatMessages field)
- [x] YouTube video metadata (thumbnail, channel name, description)
- [x] Transcription favorites with library filtering
- [x] Historical unused FTS5 removal; current development adds the separate segment/card knowledge indexes described in the [CLI contract](contracts/cli-json-v1.md)
- [x] Open-source release (GPL-3.0)

#### Video Player & UI Revamp

- [x] YouTube video metadata expansion (thumbnailURL, channelName, videoDescription)
- [x] Thumbnail cache service (download YouTube thumbnails, embedded local artwork, FFmpeg frame extraction for local video)
- [x] HLS streaming for YouTube video playback (yt-dlp URL extraction + AVPlayer)
- [x] AVPlayer SwiftUI wrapper with subtitle overlay
- [x] MediaPlayerViewModel (state machine, 10Hz time sync, seek, play/pause, speed)
- [x] Audio scrubber bar for audio-only files (44px horizontal bar)
- [x] Compact playback speed menu for audio and video playback
- [x] Playback mode auto-detection (video/audio/none)
- [x] Split-pane detail view (video 40% left, tabbed content 60% right)
- [x] Synced transcript highlighting during playback (binary search, auto-scroll)
- [x] Clickable timestamp seeking in transcript tab
- [x] Video panel collapse (full → hidden)
- [x] Two side-by-side input cards on home page (YouTube + Local File)
- [x] Transcription library view with thumbnail grid
- [x] Library filter bar (All/YouTube/Local/Favorites)
- [x] Library search and sort
- [x] Library multi-select cleanup with loaded-row selection and contextual delete confirmations

#### Prompt Library & Multi-Summary

- [x] `prompts` table + built-in/community prompt seeds
- [x] `summaries` table (one-to-many per transcription, cascade delete)
- [x] Prompt model + repository (CRUD, visibility toggle, built-in guard)
- [x] PromptResult model + repository (stored in the historic `summaries` table; CRUD, replace for regeneration)
- [x] PromptResultsViewModel (extracted from TranscriptionViewModel)
- [x] PromptsViewModel (CRUD, validation, restore defaults)
- [x] Prompt picker + generation bar with model selector
- [x] Extra instructions field
- [x] Multi-summary tab navigation + queued pipeline
- [x] Management sheet (hide built-in/community, CRUD custom)
- [x] LLMService accepts custom system prompt
- [x] Migration from `transcriptions.summary` → `summaries`
- [x] Auto-run uses selected prompt cards; zero auto-run cards is supported

### v0.6 Meeting Recording + Multilingual STT + Transforms (Implemented)

- [x] System audio capture via ScreenCaptureKit audio (macOS 14.2+)
- [x] Mic + system audio dual-stream recording (`MeetingAudioCaptureService`)
- [x] Direct source-lifecycle recovery: bounded AVAudioEngine configuration-change/callback-stall rebuilds and typed ScreenCaptureKit retries use fresh sources and require a real first buffer
- [x] Actionable meeting-source warnings for recovery and terminal interruption; amplitude-inferred mic restart remains proposed
- [x] Durable frame-derived meeting capture reports with per-source status; missing reports on legacy artifacts mean unknown rather than healthy
- [x] `MeetingRecordingService` actor with protocol-based dependencies
- [x] `MeetingRecordingFlowStateMachine` + coordinator (separate from dictation)
- [x] Recording pill UI (floating NSPanel with timer + stop button)
- [x] `sourceType` column on `transcriptions` table (file/youtube/meeting)
- [x] Meeting Recording tile on Transcribe + "Record Meeting" in menu bar
- [x] Library filter for meeting transcriptions
- [x] Meeting source mode: microphone + system audio (default), microphone-only, or system-only; Screen Recording permission requested only when capturing system audio (microphone-only needs only Microphone)
- [x] Meeting audio retention: keep forever (default), auto-delete after a configurable number of days (1–365), or delete immediately after transcription, behind an opt-in confirmation gate
- [x] Auto-generated meeting titles when an AI provider is configured
- [x] Batch transcription after recording stops (local STT using the pinned engine)
- [x] Meeting recordings get prompt library, multi-summary, chat, and export automatically
- [x] Meeting cleanup supports full deletion or stored-audio-only removal from Library and Meetings
- [x] Live transcript preview (chunked transcription during recording)
- [x] VAD-guided speech-boundary live-preview chunking with fixed 5s / 1s fallback (shipping since v0.6.24; final post-stop transcript unchanged)
- [x] Joined mic/system frame pairing with raw meeting mic capture by default
- [x] Dominant-system suppression gate for live mic chunk transcription while preserving recorded mic audio
- [x] Joiner overflow diagnostics + sync-lag observability for long-running capture sessions
- [x] Dual-source final meeting artifact keeps mic/system channel separation (stereo when both are present)
- [x] One-line headphones guidance copy in Meetings empty state
- [x] Dedicated meeting hotkey + settings section
- [x] Meeting title prefix + rename flow
- [x] Hotkey conflict prevention (dictation vs meeting)
- [x] Concurrent dictation during meeting recording (ADR-015)
- [x] Centralized STT runtime + two-slot scheduler (ADR-016)
- [x] Live panel tabs: Notes / Transcript / Ask, with Notes default (ADR-018 as amended by ADR-020; Insights dropped)
- [x] Live Ask chat with thinking-partner quick prompts + pinned after-response pills + persist-on-finalize handoff
- [x] Customizable Ask quick prompts: GRDB-backed unified prompt library with pinning, Ask Prompts sheet, and `macparakeet-cli quick-prompts` import/export
- [x] Crash-resilient meeting recovery (ADR-019): session lock files, launch/settings recovery affordance, recovered badge
- [x] Dictation AI Formatter profile implementation exists, but `AppFeatures.aiFormatterProfilesEnabled = false` keeps app/category routing, management, and History provenance out of the normal product surface
- [x] Fragmented MP4 meeting writer (ADR-019): 1s fragments, playable source audio after kill-9 up to the last fragment
- [x] Live meeting notepad (ADR-020): Notes/Transcript/Ask three-tab layout with Notes default (⌘1/⌘2/⌘3), debounced auto-save through `MeetingRecordingService.updateNotes`, lock-file extension carries notes through crash recovery, soft-cap warning at 7,500 words
- [x] Memo-steered summary infrastructure (ADR-020): `{{userNotes}}` + `{{transcript}}` template variables via `PromptTemplateRenderer` (single-pass, simultaneous), `userNotesSnapshot` captured on the `PromptResult` row at generation time. *Note: the "Memo-Steered Notes" built-in prompt that exercised this path was reverted on 2026-05-02 (see ADR-020 amendment) — the template variables remain available for custom prompts.*
- [x] Slash commands in Notes pane (ADR-020): `/action`, `/decision`, `/now` with in-view ZStack overlay (NSPanel-safe — never SwiftUI `.popover`), arrow-key + Return + Esc nav via `.onKeyPress`
- [x] Plain-noun tab strip with one ambient indicator (ADR-020 §1, amended 2026-05-02): `Notes`, `Transcript`, `Ask` plus a breathing dot on Ask while `chatViewModel.isStreaming`; `ViewThatFits` collapses the dot into the tooltip at the 360px floor
- [x] STT failure copy refinement (ADR-020): "Recording Error" → "Meeting interrupted" + Library-recovery hint wrapper around the technical detail

Calendar-related code is implemented and **enabled** (`AppFeatures.calendarEnabled = true`) after the post-#318 reliability hardening. It surfaces the Settings subsection, first-use permission prompt, search entry, reminder notifications, auto-start countdown, and coordinator polling; auto-start defaults to mode `.off`, so it is strictly opt-in. EventKit includes Microsoft 365 and Exchange calendars enabled in System Settings → Internet Accounts without a MacParakeet Microsoft sign-in:

- [x] Calendar-driven reminders (ADR-017 Phase 1): EventKit integration + first-use prompt + settings + per-calendar include list
- [x] Provider discovery: Outlook/Microsoft 365/Exchange Settings search terms, always-visible Internet Accounts guidance, and explicit/reactivation calendar refresh
- [x] Pre-meeting macOS notifications at configurable lead time (off / 1 / 5 / 10 min)
- [x] Auto-start countdown toast (ADR-017 Phase 2): 5s cancellable, top-right, non-activating
- [x] Activity-based auto-stop replacement (ADR-023 Phases A+B): enabled in the v0.7 release train, with a separate per-user setting defaulting off; scheduled end times remain removed, and app-quit or sustained dual-channel silence must persist through grace and a veto countdown
- [x] Calendar event title applied to auto-started recordings instead of date-based default
- [x] Rich pre-meeting countdown toast for calendar starts (ADR-020): attendees + service icon row + steering hint pointing the user at the Notes tab. Manual-trigger toasts unchanged
- [x] Per-event skip (ADR-017 Phase 2b / #609 / F48): persist occurrence (`dedupeKey`) or meeting/series (`eventKey`) mute; series skip only when `isRecurring`; Upcoming + coordinator share `candidates`; CLI annotates without changing membership; owning countdown re-evaluated under the full new policy; skip/unskip rearms without a fetch; no optional-invite auto-exclude. Plan: [`plans/active/2026-09-14-issue-609-calendar-event-skip.md`](../plans/active/2026-09-14-issue-609-calendar-event-skip.md)

### Optional Local STT Engines

- [x] WhisperKit dependency and `WhisperEngine` wrapper with local model cache at `~/Library/Application Support/MacParakeet/models/stt/whisper/`
- [x] Nemotron 3.5 Beta engine via FluidAudio CoreML, surfaced as opt-in local multilingual ASR with explicit model download/delete/status controls
- [x] Nemotron Speech Streaming EN 0.6B surfaced as a second opt-in English-only Beta build with persisted model selection (multilingual default) via the Settings Nemotron Model card, `config set nemotron-model`, `models select nemotron-english-1120ms`, and `transcribe --nemotron-model`; dictation streams live partials (live transcript preview) like the multilingual build, while file/meeting jobs run batch-at-stop
- [x] Cohere Transcribe via FluidAudio CoreML, surfaced on `main` as an opt-in downloaded local accuracy engine for batch dictation, file transcription, and meeting finalization; no live preview. Checkpoints 03-2026 (plain text), 2.0 Nano and 2.0 (word timestamps and speaker labels) through FluidAudio 0.18.7, selected in the Cohere Model card or with `--cohere-model` / `config set cohere-model`
- [x] `SpeechEnginePreference`, `SpeechEngineSelection`, `ParakeetModelVariant`, and `NemotronModelVariant` persisted or modeled through `UserDefaults` where user-selectable
- [x] Settings → Speech Recognition segmented engine picker plus Parakeet Model, Nemotron Beta, Cohere Language, and Whisper Language cards/controls
- [x] Engine switching blocked while jobs are queued/running or a meeting speech-engine lease is active
- [x] CLI `transcribe --engine parakeet|nemotron|whisper|cohere --language <code> --parakeet-model app-default|v3|v2|unified|orukeet --cohere-model app-default|03-2026|2.0-nano|2.0`, `config set parakeet-model`, `config set nemotron-language`, `config set cohere-language`, `config set cohere-model`, and `models download parakeet-v2|parakeet-v3|parakeet-unified|parakeet-orukeet|nemotron-multilingual-1120ms|nemotron-english-1120ms|cohere-transcribe|cohere-transcribe-2-nano|cohere-transcribe-2|whisper-large-v3-v20240930-turbo-632MB`
- [x] Optional Orukeet preview as a Parakeet variant (`ParakeetModelVariant.orukeet`), not a fifth engine. Default remains v3. Own pinned Core ML cache, `engineVariant=orukeet`, no native streaming, tail preview, or custom vocabulary. Weights are CC BY-SA 4.0 and are not bundled.
- [x] Meeting recordings capture the active engine/language at start and preserve it through metadata, lock files, crash recovery, and final transcription

### v0.6 Productized Transforms

- [x] `Prompt.Category.transform` rows for saved Transforms, with built-in `Polish`, `Distill`, and `Decide`
- [x] `keyboardShortcut` and `runningLabel` prompt columns for global hotkeys and floating progress copy
- [x] `TransformsHotkeyRegistry` single event tap, collision detection, and default `Control-Option-1`, `Control-Option-2`, and `Control-Option-3` built-in bindings
- [x] AX-first selection capture with clipboard fallback, in-place replacement, cancel/error clipboard restoration, and progress pill
- [x] Transforms sidebar tab and management UI enabled on `main` by `AppFeatures.transformsEnabled = true`
- [x] Local Transform history with input/output/source-app/timing stored in `transform_history`
- [x] CLI `transforms` and `transforms history` command trees for headless provisioning and verification

### v0.8 Library, meetings, and transcript workflow (Stable download 0.8.10)

Shipped across 0.8.0–0.8.10. The separate next-release Beta reminder item below is not in the published stable download. Feature detail lives in [spec/02-features.md](02-features.md); this list is the release-train summary, not a second checklist.

- [x] Meeting import and split, with matching public CLI 4.1+ commands
- [x] Timed transcript corrections with Undo/Redo across display, playback, retrieval, exports, and AI
- [x] Live transcription during recording (default on) plus independent microphone/system-audio startup
- [x] Per-event calendar skip and Microsoft 365/Exchange calendar setup through EventKit
- [x] Library labels, grid/list layouts, and Seed of Life covers when a recording has no thumbnail
- [x] DAPT export, rich Markdown results/chat, and per-prompt inference settings
- [x] Capture/recovery hardening from 0.8.0–0.8.2 (Bluetooth/route changes, stuck-mic source isolation)
- [x] Start meetings muted (default off), Clean English “um” stripping with a Portuguese/German opt-out, and optional preserved discarded dictations
- [x] Skip the microphone during first-run if you only transcribe files; dictation still asks before the first capture
- [x] AI Formatter off by default for new installs, with separate dictation and transcript prompts
- [x] Optional streaming-cursor dictation insert (Settings → Dictation, default off); paste remains the default path
- [x] First-class Moonshot, DeepSeek, Qwen, Z.AI, and MiniMax LLM providers
- [x] Sonoma Parakeet TDT encoder stays off ANE
- [x] Hold-to-talk restored for an already-granted microphone, Fn admitted with Caps Lock latched, and cancelled/Undo overlay tightened while hold-to-talk stays 16pt
- [x] 0.8.10 release: exact speaker count before a file or link transcription, one-word speaker turns kept, unclaimed system words labelled Unattributed and left out of the count, transcript find and replace, optional second dictation shortcut, exact dictation-chord matching, opt-in meeting URL controls, meeting-microphone retry and missing-side warning, bounded live-preview and cleaned-mic memory, meeting notes in Summary for new libraries, current Claude model ids, and bundled CLI 5.1.0

- [x] Next app release, opt-in Beta: activity-based Record / Not now reminders, default off. Release builds of this source expose the setting. Full-suite failures and native/browser qualification remain explicitly tracked in the [rollout amendment](../plans/active/2026-06-14-meeting-activity-detection.md#2026-10-19-amendment-opt-in-beta-runtime).

Voice profiles, encrypted share links, app-aware AI Formatter profiles, and in-process MLX remain gated as in the flag table above.

## Documentation audit

The [2026-09-07 alignment audit](../docs/audits/2026-09-07-documentation-alignment.md)
records source coverage, corrected drift and verification limits. Its separate
[improvement notes](../docs/research/2026-09-07-documentation-audit-followups.md)
are proposals, not accepted architecture or release requirements.

## For Coding Agents

Start with [`../AGENTS.md`](../AGENTS.md) for build commands, repo conventions,
and the active agent workflow. This spec index is the map to product behavior,
architecture, and accepted decisions.

Old `REQ-*` IDs are historical. The manual requirements/traceability workflow
is retired; the legacy index lives at
[`../docs/historical/requirements-legacy.yaml`](../docs/historical/requirements-legacy.yaml)
for old references only.
