# MacParakeet UI Patterns

> Status: **ACTIVE**

## Overview

MacParakeet has these primary UI surfaces:
1. **Main Window** -- Sidebar + content area; **Transcribe** is the unified capture hub for all three modes
2. **Idle Pill** -- Persistent floating indicator, always visible when not dictating or meeting-recording
3. **Dictation Overlay** -- Compact pill for recording state
4. **Meeting Recording Tile** -- Capture tile on the Transcribe tab; reflects live recording state
5. **Meeting Recording Pill** -- Default-on, hideable floating pill during meeting recording (sacred geometry icon); shares state with the Transcribe tile
6. **Meeting Recording Panel** -- Floating Notes / Transcript / Ask panel with audio levels and stop controls
7. **Meetings Workspace** -- Dedicated route for upcoming, live, and saved meeting work
8. **Ask Workspace** -- Durable, source-scoped research conversations across selected Library transcripts
9. **Transforms Tab** -- Productized selected-text rewrite management for `Polish`, `Distill`, `Decide`, and custom Transforms
10. **Transform Progress Pill** -- Floating progress/cancel surface while a Transform is running
11. **Menu Bar** -- Quick access and status
12. **Calendar Countdown Toasts** -- Implemented and enabled (`AppFeatures.calendarEnabled = true`); surface only when a user opts into calendar auto-start. Phase 2b: toast ✕ persists an occurrence skip (#609).
13. **Settings** -- Preferences, permissions, local speech models, and update controls; calendar controls appear once Calendar access is granted

Design philosophy: **Simple, native, stays out of the way.** No chrome, no clutter. The app should feel like part of macOS, not a web app in a wrapper.

---

## Brand And Asset Sources

- In-app brand surfaces use the canonical parakeet PNG through
  `BreathWaveIcon.brandMark` and `BreathWaveLogo`; see
  `docs/brand-identity.md` for sizing, tinting, and usage rules.
- App chrome uses `DesignSystem.Colors.accent`, the warm coral-orange brand
  accent (`#E86B3B` in the light palette). System colors carry the rest of the
  UI.
- Promotional and editorial design uses `brand-assets/`: the recolorable
  `parakeet-line.svg`, Pop palette, composition templates, and generated PNG
  exports. The Pop palette is for campaigns, posters, social assets, and launch
  moments; it must not leak into app chrome.

---

## Main Window (v0.1)

### Layout

```
┌──────────────────────────────────────────────────────────────┐
│  MacParakeet                                          ─ □ ✕  │
├──────────────────┬───────────────────────────────────────────┤
│  Sidebar         │  Content                                  │
│  ────────────    │  ───────────────────────────────────────  │
│                  │                                           │
│  🎤 Transcribe   │  [Depends on sidebar selection]           │
│  🗂 Library      │                                           │
│  🕒 Dictations   │  - Transcribe: 3-mode capture hub        │
│  📖 Vocabulary   │  - Library: Grid or list                 │
│  ✦ Transforms    │  - Dictations: History list               │
│  💬 Feedback     │  - Vocabulary: Processing mode + manage   │
│  ⚙ Settings      │  - Transforms: Rewrite selected text      │
│                  │  - Feedback: Form + community link        │
│                  │  - Settings: Grouped form                 │
│                  │                                           │
└──────────────────┴───────────────────────────────────────────┘
```

Minimum window width: 800pt.

### Sidebar

The sidebar uses NavigationSplitView with flat items (icon + label):

- **Transcribe** (`waveform`) -- Capture hub: YouTube card + file drop card + Meeting Recording tile
- **Library** (`square.grid.2x2`) -- All transcriptions; every filter offers the same persistent Grid/List switch, and the header **Prompts** button opens transcript prompt management
- **Ask** (`bubble.left.and.bubble.right`) -- Saved conversations over explicitly selected Library transcripts; a separate destination from transcript chat and live meeting Ask
- **Dictations** (`clock.arrow.circlepath`) -- Flat history list with bottom bar player
- **Meetings** (`person.2.wave.2`) -- Workflow space for upcoming, live, and saved meeting work; visible when `AppFeatures.meetingRecordingEnabled` is true
- **Transforms** (`sparkles`) -- Saved selected-text rewrites backed by `.transform` prompt rows; visible when `AppFeatures.transformsEnabled` is true
- **Vocabulary** (`book.fill`) -- Processing mode, pipeline guide, custom words & snippets management
- **Feedback** (`bubble.left.and.text.bubble.right`) -- Bug reports, feature requests, community link
- **Settings** (`gearshape`) -- Dictation prefs, meeting recording prefs, storage, permissions

Meetings now has a dedicated workspace while remaining visible in Library.
Meeting **capture** still lives on the Transcribe tile, hotkey, menu bar, and
Meetings workspace; meeting **browse** lives both in the Meetings workspace and
under Library's Meetings filter. Reason: Library remains the universal archive,
while Meetings is the workflow surface for upcoming calendar context, the active
recording state, recent meetings, recovery states, and intelligence readiness.

The Meetings overview uses the available content width with 20pt side insets
and 16pt section spacing. At 960pt content width it places a flexible meeting
list beside a 300pt utility rail; narrower windows stack the sections. The
recording tile uses compact insets and a content-driven minimum height so status
messages can grow. Search, label filters, and Select Many share one toolbar. The
search field absorbs leftover width when that row fits; when it does not, the
search field moves above the filters and those controls stay in place. Bulk
actions retain their own contextual bar. Calendar Off is explained once in the
inline controls, including what connecting Calendar enables before access is
granted. Loading, permission, error, and upcoming-event states remain visible
when applicable.

Upcoming calendar rows stay list-like: no persistent Skip button. A context
menu offers **Don't auto-record this meeting**, and **Don't auto-record this
repeating meeting** only when `event.isRecurring` is true (`externalId` alone
is not enough). Skipped rows remain visible at reduced opacity: **Won't
auto-record this time** for an occurrence skip on a collapsed series row,
**Won't auto-record this series** for a recurring event-level skip, **Won't
auto-record** for a one-off (occurrence or event-level). Undo is
**Auto-record again**, or **Auto-record this repeating meeting again** for
series. In notify-only mode the row caption states that MacParakeet won't
remind you or start recording. The auto-start toast ✕ is always this
occurrence, not a session-only dismiss. Skip never lives as a Settings list
of events; per-calendar include stays the coarse filter. Collapse plus the
Upcoming cap means not every fetched occurrence is reachable from this list.

Column width: `min: 160, ideal: 180, max: 220`. Window minimum width: 800pt.

### Ask Workspace (development)

Ask is a top-level destination adjacent to Library. A new conversation starts
with an empty source set; **Ask selected** in Library creates a conversation
with the chosen records. The conversation menu provides New, recent
conversations, Rename, and Delete. Deleting a conversation removes its own
questions, answers, and draft; Library sources remain intact.

The header shows the conversation title and selected-source count. A compact
source strip names up to two sources and summarizes the remainder. The thread
and composer stay at readable width; the footer shows the configured provider
and model. Remote consent identifies the provider and explains that the
question, relevant conversation context, and selected excerpts may be sent.
Stopping a run preserves its question and records an explicit cancelled state.
If the process exits before a terminal write, the durable assistant placeholder
remains marked incomplete.

**Choose sources** opens a searchable sheet, initially filtered to meetings.
Users can switch to all source types and filter by title, date, type, or
existing labels. Selection remains intact while filters change; up to 32
completed Library transcripts can be selected. Apply replaces the active
membership and starts a new context section; Cancel leaves the prior section
unchanged. A changed context keeps earlier messages visible without reusing
them in future model input.

Selecting a citation opens the evidence inspector on the right in a wide window
or as a sheet at narrower widths. It shows the current source title/date and
revision-checked passage, including a timecode when one is available; the
**Open in Library** action returns to that recording. Untimed legacy edits and
text-only sources use a text passage label. Changed, missing, or invalid evidence
shows an unavailable-state explanation instead of substituting new transcript
text for old evidence. Inspection is independent of the current source set:
removing a source from a conversation does not hide its valid historical citations.

Content transitions between tabs use `DesignSystem.Animation.contentSwap` (0.2s easeInOut).

### Transcribe Tab (capture hub)

```
+------------------------------------------------------------+
|  +----------------------+  +--------------------------+    |
|  |  > YouTube           |  |  Drop a file             |    |
|  |  [Paste link]   [->] |  |  [Browse Files]          |    |
|  |                      |  |  MP3, WAV, M4A, MP4...   |    |
|  +----------------------+  +--------------------------+    |
|  +------------------------------------------------------+  |
|  |  o  Record Meeting                          * Start  |  |
|  |     Selected audio sources, transcribed locally         |  |
|  +------------------------------------------------------+  |
+------------------------------------------------------------+
```

Two big input cards on top (equal weight), one ~96pt strip below (lighter weight — meeting capture is a single-click action, doesn't need real estate for paste fields or drop areas). The Meeting Recording tile is gated behind `AppFeatures.meetingRecordingEnabled`; when disabled it's hidden and the layout collapses to two cards.

### Meeting Recording Tile

A horizontal strip on the Transcribe tab. Mirrors the floating recording pill's visual language (flower-of-life rosette + stem + leaves) at a larger scale on a light surface — green strokes on `surfaceElevated` instead of the pill's white-on-black.

States, all bound to the long-lived `MeetingRecordingPillViewModel` shared with the floating pill:

- **Idle**: green rosette + stem (subtle 4s glow breathing), "Record Meeting" + subtitle, red "Start" capsule on the right.
- **Starting**: capture is requested; pause/elapsed stay inactive until the first usable buffer is accepted. Mute stays non-toggleable until the microphone is ready. When **Start meetings muted** is on and the source captures a microphone, the live panel shows the muted mic control disabled during this state. Stop remains available and saves any audio already written. A selected source may still be pending.
- **Recording**: rosette rotates (12s/turn — matches the floating pill exactly), audio halo grows with mic level, breathing red dot + monospaced MM:SS timer, white-on-red Stop button. Border picks up `recordingRed` opacity.
- **Completing / Transcribing**: spinner replaces rosette; "Wrapping up..." then "Transcribing..." labels. Completing is the floating pill's ~1 s collapse flourish. If that pill is hidden (Settings, quit-time dismiss, or no window), the shared view model skips completing so the tile cannot stick on "Wrapping up...". Transcribing then completed still run for the saved-celebration and auto-revert to idle.
- **Completed**: green checkmark + "Saved to Library"; auto-reverts to idle.
- **Error**: amber triangle + recovery message; auto-dismisses through the recording flow coordinator.

The tile body is informational. Only the visible Start and Stop capsules are real SwiftUI `Button`s, and both call the same `toggleRecording` path the menu bar uses. Completing, transcribing, completed, and error states render as inert status surfaces and must not expose button traits or no-op accessibility actions. The floating pill stays visible by default during recording so users who hide the main window keep an active control surface; users can hide it in Settings and continue controlling the live recording from the status menu, hotkey, or Meetings surfaces.

### Library Layouts and Meeting States

When list mode is selected, the view renders a date-grouped list (`Today` / `Yesterday` / `Previous 7 Days` / `Previous 30 Days` / `{Month Year}`) using `MeetingDateGroupHeader` + `MeetingRowCard`. Routine retained-audio state does not add repeated text pills: retained audio has no marker, while no retained path uses a quiet crossed-waveform icon with a tooltip and keyboard-accessible explanation that the transcript remains available. A no-retained-path state is not proof that a user deleted the audio. Unexpected missing audio remains an explicit amber warning so recovery expectations stay visible before the user opens a menu.

A finalized meeting whose `meetingCaptureReport.quality` is `partial` shows the
existing **Partial audio** badge in both its Library row and thumbnail card, and
the existing **Partial meeting audio** banner in transcript detail. The shared
presentation explains elapsed versus captured duration and each degraded source.
Healthy silent system audio adds no warning; silence also adds no extra message
when another source has a genuine capture failure. Missing, interrupted, failed,
or short capture and playback fallback remain visible. This state is durable and
appears after finalization; it does not add a live alert or automatically restart
ScreenCaptureKit during a meeting.

Every Library filter, including Meetings, exposes a compact Grid/List segmented
control in the header. With no stored choice, Meetings uses the date-grouped list
and other Library contexts use the grid. Browsing and switching filters do not
save a preference. An explicit Grid or List choice is global across Library
contexts and persists across launches; the separate Meetings workspace is unchanged.
List mode reuses the date-grouped row presentation and adds the transcription
source beside the title; thumbnail cards also show the source. Source
attribution is drawn only where the active context leaves the source open,
resolved from the same `(scope, filter)` pair as the library query. `All` and
`Favorites` admit any source and show the icon with its text. `Podcasts`,
`Local`, `Meetings`, and every filter inside the Meetings workspace admit
exactly one source, so the label is omitted rather than repeating the filter.
While a source-filter query reloads, existing cards retain the attribution
resolved for their displayed result set; the destination context applies only
when its rows publish.

While a Library refresh or Load More query is pending, a successful single-item
favorite change, recording deletion, or meeting-audio deletion invalidates that
query's older snapshot. After any successful bulk recording/audio deletion,
refresh the current requested window even if a query finished while the bulk
operation was suspended. A page can read after an early target is deleted but
publish before later targets finish, so its completed loading state does not
prove that its offsets remain valid. Preserve failed-item selection and the
bulk failure summary if the replacement read also fails. Publish the successful
mutation immediately and run
the replacement database read off the main actor through the normal cancellable
page loader. The refreshed result keeps the requested page window and current
filters, so deleted rows/audio affordances cannot reappear and a deletion cannot
shift pagination past an unseen recording. A subsequent filter or query change
supersedes this replacement. If the mutation succeeds but the refresh fails,
retain the updated rows, selection, pagination and displayed source attribution;
report the refresh failure separately, without claiming the saved mutation failed.

`Video` has narrowed the source to one family but not to one platform, so it
shows the platform's own brand mark from `Resources/BrandGlyphs` without the
word. The word is dropped only where such a mark replaces it: a source that
maps to more than one platform (`Podcast` covers any feed, `Video` covers
Twitch and unrecognized hosts) or whose asset fails to load keeps its text,
because the SF Symbol fallback is shared by seven sources and separated only
by tint, which names nothing to a reader who cannot distinguish those colors.
The brand mark is hidden from accessibility, so the label supplies the source
name that the logo carries visually. Search, filters,
contextual actions, pagination, export, and bulk selection behave identically in
either layout.

Thumbnail cards show transcription failure, stopped transcription, and pending
background transcription independently of routine retained-audio state. Queued and running
finalization both use the persisted `processing` status and the existing
**Transcribing** presentation, never a completed claim. A stale or partial snippet
must not hide a card's non-completed status. Missing audio, recovery, and
partial-capture warnings remain explicit rather than being compressed into a
routine state icon.

When a grid card has locally cached or successfully loaded remote artwork, that
real artwork remains first. A remote image that is still loading keeps its loading
surface. When no artwork exists or remote loading fails, the 16:9 area shows a
static Seed of Life cover derived only from the transcription UUID and fixed
v2 recipe. Seven equal circles share one night field; the UUID rotates the
figure, lights one or two rings, and shifts sage ink by at most 12°. The cover
does not encode source, status, audio, transcript, confidence, title, duration,
or time, and it does not use brand coral or a gold nucleus. The cover has no
text or animation, so existing title, duration, source, and lifecycle chrome stay
legible and authoritative outside the artwork. The construction and input rules
are recorded in
[`docs/design/2026-09-15-cover-geometry/philosophy.md`](../docs/design/2026-09-15-cover-geometry/philosophy.md).
List rows retain their existing snippet-first preview behavior, including while
a meeting with saved transcript text is being retranscribed.

Favorited Library items show a small filled amber star beside their title in
grid, list, and transcript detail. It is a passive status marker with a
**Favorite** tooltip and accessibility label; the existing item menu keeps the
Add/Remove Favorite action. Unfavorited items show no empty star. The marker
applies consistently to meetings, imports, and URLs without changing favorite
persistence or filtering.

Opening an empty processing meeting row must preserve that same lifecycle
truth. The transcript pane shows an indeterminate "Transcribing meeting"
surface, states that the audio is saved and final transcription continues in
the background, and tells the user they may leave and return later. It must not
use the terminal "No transcript available" empty state. Edit and Retranscribe
are unavailable while the row is processing. After the row reaches a terminal
state, Text mode permits Edit even when transcription produced no text so the
user can enter it manually; Retranscribe still requires retained audio. If the
matching detail page is already open when background finalization finishes, it
refreshes in place on either success or terminal failure, even while another
meeting is recording. That in-place refresh must not navigate, activate a
window, or replace an unrelated open detail page. Recorder-idle queued
completion may still present the finished meeting, matching the existing
queued-completion behavior.

### Transcription Labels Popover

Label editing uses a compact popover anchored to the action that opened it from
Library, the Meetings workspace, or any saved-transcription detail. Labels are
shared by meetings, podcasts, videos, and local files. The popover floats above
the current context without masking or resizing it. It has a **Labels** heading,
a focused full-width **Search or create a label** field, and a content-sized
results region capped to the space available for the popover. **Manage labels…**
opens a separate sheet for shared-label maintenance. Clicking outside or pressing
Escape dismisses the assignment popover.

The source tabs — Meetings, Podcasts, Video, and Local — are the transcription
types. The product does not add a second, user-defined "meeting type" taxonomy.
Legacy custom meeting types are migrated to labels without removing the legacy
database value, preserving downgrade compatibility.

Result prompts expose an **Available for** label cloud in the Prompt Manager.
**All transcriptions** is the default. Selecting one or more colored labels
makes the prompt available when any selected label is present, across meetings,
podcasts, videos, and local files. The same availability gate applies before
automatic generation; the prompt's existing per-source Auto-Run setting remains
the source of truth for whether matching content runs automatically.

The label editor keeps every assigned label in a separate wrapping token area
below search, even when the query matches none of them. The region grows for
small content and scrolls only after its height cap, so each assigned token and
its remove action remains reachable. Available labels appear even with an empty
query; every match is reachable by scrolling, and a valid unmatched query puts
**Create “name”** next to the available-label results. Selected and available
rows use a color dot, name, and state icon; tokens retain a reachable remove
action. Pressing Return reuses an exact match or creates and immediately assigns a new value. Long
labels truncate visually only after preserving their full tooltip and
accessibility name.

The management sheet searches active and archived labels and creates new ones.
Each row can rename a label, choose **Automatic** or a compact stored palette (`coral`, `green`,
`amber`, `red`, `purple`, `blue`), and archive or restore it. Automatic clears
the stored token; missing or unsupported tokens map deterministically from UUID
bytes. Archive hides a label from new choices while retaining existing
assignments and label-targeted prompt rules. There is no hard-delete control.
Every label surface resolves the same stored ID and palette token, so reordering,
renaming, filtering, and restart do not change its color.

Library's compact **Labels** / **Labels · N** filter trigger opens a searchable
vertical option list with color dots, names, and selected checks. It states
**Match any selected label**, retains the existing OR query semantics, offers
**Show selected**, and provides a scoped Clear action. Search or Show selected
only changes visible options; neither removes a label assignment. No Any/All
mode or persistent toolbar row of filter pills is added.

### Saved Meeting Notes

Every saved meeting detail exposes a dedicated `Notes` tab immediately after
`Transcript`, including meetings with no notes and meetings whose transcription
is still processing. Notes are an editorial layer and never appear inside the
factual transcript pane. The tab always shows an editable plaintext
`TextEditor`, including when notes are empty, with Copy, word count, and the
existing 7,500-word soft-cap warning. The separate 8,000-word cap bounds notes
sent to prompt assembly; it does not truncate stored notes.

The Notes pane is an open writing surface, without nested cards or an editor
border. A compact “Your notes” heading and Copy action sit above a flexible,
full-height editor using the 15 pt reading-body size and 5 pt line spacing.
The pane reuses the detail view’s outer inset with an additional 8 pt horizontal
writing margin. It has no fixed minimum editor height, so shorter windows can
keep the word count and save/retry controls visible. Copy remains in place but
is disabled when the draft is blank or belongs to another meeting. An enabled,
empty editor shows a non-interactive writing prompt. VoiceOver describes
automatic saving only while the editor is enabled. A deleted meeting hears that
its notes were not saved, and a mismatched meeting hears that notes cannot be
edited right now. The Copied confirmation clears when the draft changes, the
displayed meeting changes, or the pane disappears. Save status, word count, and
warnings stay below the editor.

Changes auto-save to SQLite after a 500 ms idle debounce. The status is hidden
on entry, including for empty notes. Editing shows a small spinner; a successful
save briefly shows a muted green check before the status disappears. These
routine states use icons with tooltips and accessibility labels, in a fixed-size
slot. Save failures retain visible text and Retry. The word count remains
separate and uses singular wording for one word. The editor stays writable
during persistence.
Leaving the tab, leaving the detail page, or starting an LLM action flushes the
latest draft and refreshes the derived meeting files once. Ordinary quit also
flushes pending file refreshes, including drafts already saved to SQLite.
The debounce does not rebuild transcript or prompt-result files. Chat and result
prompts never start after a failed database flush, so they
cannot receive stale notes. Saving blank or whitespace-only text clears the
canonical value. Database success remains authoritative even if the
derived-artifact refresh reports a separate retryable warning. Successive
saves use database last-writer-wins semantics. Notes, title and speaker rename
refreshes are ordered per meeting and reread the committed row before writing.
Other producers, including the CLI, retain their existing refresh behavior.

A notes-save error banner belongs to the selected meeting. Selecting another
recording dismisses that banner while retaining the failed draft and its retry
state in the notes coordinator. Same-meeting metadata refreshes and background
saves for other meetings preserve the banner; unrelated diagnostics remain intact.

### Result Prompt Meeting-Notes Context

The expanded configuration area of every result-prompt card includes an
**Include meeting notes as context** checkbox and this help text:

> Send your meeting notes to the selected AI provider as context, including
> spelling corrections and reference URLs. Linked pages are not fetched.
> Changes apply to new results; Regenerate keeps the original setting.

The checkbox is present for built-in and custom result prompts and absent for
Transforms. It is off by default except for the built-in **Summary** prompt in
a newly created prompt library, where it is on; existing libraries keep their
saved choice, including an explicit opt-out. Custom-prompt Create/Edit sheets
expose the same choice (off by default); an enabled card may show a quiet
`Meeting notes` context badge.

On a meeting, the generation popover states whether the selected prompt will
send notes. A saved meeting result shows its recorded notes snapshot when one
exists. The result page stays quiet when the meeting's current notes are
empty, including when notes were off, when notes were enabled but empty at
generation time, and for imported or unlinked results with no notes receipt.
When current notes are non-empty and this result did not use them, the result
toolbar shows a quiet **Notes not included** control. Its popover explains the
remedy: generate a new result after enabling **Include meeting notes as
context** when the result's prompt had notes off (**Regenerate** keeps that
original setting), or **Regenerate** when notes were enabled but none existed
yet. Imported or unlinked results without a notes receipt stay quiet even when
notes exist now, and do not claim a disabled setting or point at a prompt
setting.
The primary UI does not mention `{{userNotes}}`: that variable remains an
advanced custom-template compatibility mechanism. Chat/Ask does not gain this
checkbox and retains its existing automatic use of committed meeting notes.

This UI was implemented and locally verified on 2026-09-05. Release
availability follows the normal channel process.

### Local Transcription Rename

Local transcription rows expose `Rename...` with a `pencil` symbol in the same Library card/context menu as `Open`, placed before selection and destructive actions. The dialog is compact, prefilled with the effective display title, and rejects blank titles. Until the user explicitly renames it, a Local row's effective title is its original media filename rather than transcript-derived opening words. Rename is a display-metadata operation only: the original source filename/path remain unchanged, and copy-on-import/media-retention behavior is not implied.

The transcript detail header uses the same effective title as the Library. The pencil affordance is available for supported title-editing sources: meetings through the existing meeting title path, and local file transcriptions through the persisted title override path.

Meeting rename publishes the row returned by its database write; a missing
record is an error, not a successful local rename. Library and Recent Meetings
replace any in-flight meeting-capable query snapshot while preserving its
requested page window. Idle date-sorted windows update in place; title sorting
and search membership are re-evaluated. Non-meeting-only queries are unaffected.

### Library Multi-Select Cleanup

Library offers a `Select Many...` secondary action when there are visible rows. Selection mode keeps actions in a contextual bar above the content: `Cancel`, `Select All` (which targets the loaded rows only, so deletion never reaches unloaded records), `Clear`, `Remove Audio Only...` for selected meetings with stored audio, and `Delete Items...` / `Delete Meetings...` for full deletion.

Selected cards and meeting rows use the app accent/coral selected state. Destructive red is reserved for confirmation actions and destructive menu items, not for the selected state itself. Meeting full deletion removes the meeting row, transcript, stored audio, notes, AI results, and chats when those optional artifacts exist. `Remove Audio Only...` removes only stored meeting audio and leaves the transcript plus optional notes, AI results, and chats. Confirmation copy must state that playback and retranscription become unavailable unless the user saved a copy of the audio.

The dedicated Meetings workspace mirrors the Library meeting cleanup model for Recent Meetings, using the same top contextual action bar, keyboard handling, and confirmation copy.

---

## Dictation History (v0.1)

### Layout

Full-width flat chronological list with bottom bar audio player. No split pane — dictations are typically short (a sentence or two), so a detail pane wastes space. Content transitions use `DesignSystem.Animation.contentSwap`.

```
┌──────────────────────────────────────────────────────────────┐
│  🔍 Search dictations...                                      │
├──────────────────────────────────────────────────────────────┤
│                                                              │
│  TODAY                                                       │
│  ┌──────────────────────────────────────────────────────┐    │
│  │  2:34 PM │ Can we move the standup to 3pm tomorrow?  │    │
│  │     12s  │ I have a conflict with the design review, │    │
│  │          │ so it would be great if we could shift it  │    │
│  │          │ by an hour.           [▶] [📋] [···]       │    │  ← hover actions
│  └──────────────────────────────────────────────────────┘    │
│  ┌──────────────────────────────────────────────────────┐    │
│  │ 11:02 AM │ Remember to update the API documentation  │    │
│  │      8s  │ before the release.                       │    │
│  └──────────────────────────────────────────────────────┘    │
│                                                              │
│  YESTERDAY                                                   │
│  ┌──────────────────────────────────────────────────────┐    │
│  │  5:15 PM │ Hi Sarah, following up on our             │    │
│  │     23s  │ conversation about the Q3 budget...       │    │
│  └──────────────────────────────────────────────────────┘    │
│                                                              │
├──────────────────────────────────────────────────────────────┤
│  [▶ 32pt]  "Can we move the standup..."  ═══░░░  0:03/0:12  [✕] │  ← bottom bar player
└──────────────────────────────────────────────────────────────┘
```

### Row Anatomy

```
┌──────────────────────────────────────────────────────────┐
│  {time}  │  {full transcript text}     [▶] [📋] [···]    │  ← hover actions (right)
│  {dur}   │                                               │
└──────────────────────────────────────────────────────────┘

Components:
- Timestamp column: 56pt wide, right-aligned — time (caption.monospacedDigit) + duration below (caption2.monospacedDigit, tertiary)
- Transcript: cleanTranscript ?? rawTranscript; long entries collapse to 3 lines with an expand/collapse toggle, shorter entries show in full
- Text selection enabled on transcript
- Hover actions: Play (if audio) + Copy + three-dot Menu (Download Audio, Delete)
- Currently-playing row: subtle accent tint background (accentColor 6%)
- Hover background: subtle tint (primary 4%)
- Context menu: Play/Pause, Copy, Download Audio, Delete (⌘⌫)
- Bulk-selection mode (mirrors Library): per-row selection circles plus a contextual action bar when active; no accent bar or List(selection:) in the default browsing state
- Delete shows confirmation alert (shared at view level, not per-row)
```

### Bottom Bar Audio Player

Fixed 52pt bar at the bottom of the history view. Slides in when audio is playing, slides out when stopped.

```
┌──────────────────────────────────────────────────────────────┐
│  [▶ 32pt accent circle]  "Transcript snippet..."  ═══░░░  0:15 / 2:30  [✕]  │
└──────────────────────────────────────────────────────────────┘

Components:
- Accent-filled 32pt circle with white play/pause icon (identical to old playback card)
- Single-line transcript snippet for context (callout font)
- 120pt capsule progress bar (playbackTrack / playbackFill tokens)
- Monospaced time display (timestamp font)
- Close button (xmark.circle.fill) calls stopPlayback()
- Background: controlBackgroundColor with top Divider
- Transition: .move(edge: .bottom).combined(with: .opacity)
```

---

## Idle Pill (v0.1)

Persistent floating pill centered on the bottom (default), top, left, or right edge of the screen, always visible when the app is running and not actively dictating. Provides a visual anchor so users always know MacParakeet is ready.

### Dimensions

- **Collapsed:** 48×10pt dark grey capsule (subtle nub); 10×48pt on the Left or Right edge
- **Expanded (hover):** 148×30pt dark capsule with dots + tooltip on the screen-facing side (above at the bottom edge, below at the top). On the Left or Right edge the capsule is 30×148pt with the dots in a column, and the tooltip stays horizontal beside it, toward the screen center
- **Position:** Settings → Dictation → Pill position: Bottom (default), Top, Left, or Right. Bottom and Top are horizontally centered, Left and Right vertically centered, all 12pt inside `visibleFrame` so the Dock and menu bar stay clear. Top also reserves menu-bar/notch height when the menu bar auto-hides or an app is full screen. On Left and Right the pill turns to run along the edge (the idle nub is 10×48, the recording pill stacks Cancel, timer, waveform, and Stop top to bottom). All text stays upright: the tooltip, loading caption, live readout, and command prompt stay horizontal beside the pill, toward the screen center. Text states without a recording pill (Undo, processing messages, no-speech, errors) keep their horizontal shapes on the edge. Idle pill and live overlay share this placement and move immediately when it or the screen layout changes.
- **Panel:** NSPanel, `.nonactivatingPanel`, `.borderless`, `.floating` level

### States

**1. Collapsed (Idle)**

```
┌────────────────────────────┐
│         ╭──────╮           │
│         ╰──────╯           │  ← subtle dark grey nub
└────────────────────────────┘

- 48×10pt dark grey capsule (25% white, 90% opacity)
- Subtle inner capsule stroke (white 6%)
- No accent line — minimal footprint
```

**2. Expanded (Hover)**

```
  ╭────────────────────────────────────────────╮
  │  Click, tap fn or hold fn to dictate       │  ← tooltip bubble
  ╰────────────────────────────────────────────╯
┌──────────────────────────────────────────┐
│    ╭──────────────────────────────╮      │
│    │  · · · · · · · · · · · ·    │      │  ← 12 small dots
│    ╰──────────────────────────────╯      │
└──────────────────────────────────────────┘

- 148×30pt expanded dark capsule (black 85%)
- 12 small dots (3pt, white 25%) inside pill
- Tooltip bubble above (below when top-anchored, beside the pill on the Left or Right edge): "Click, tap fn or hold fn to dictate"
  - Shortcut tokens in pink (0.85, 0.55, 0.75)
  - Dark capsule background (black 90%) with white 10% stroke
```

### Behavior

- **Show:** On app launch and after every dictation exit (stop, cancel, error, dismiss)
- **Hide:** When dictation starts
- **Click:** Starts persistent dictation (same as the hands-free shortcut)
- **Hover:** Expands pill, shows tooltip
- **Mouse exit:** Collapses pill, hides tooltip
- **Focus:** Never steals focus (non-activating panel)
- **Spaces:** Visible on all spaces and fullscreen apps

### Animation

| Animation | Duration | Curve | Usage |
|-----------|----------|-------|-------|
| Pill expand/collapse | 0.35s | `.spring(dampingFraction: 0.8)` | Hover state change |
| Tooltip appear | 0.2s | `.easeOut` + scale 0.9→1.0 | Show on hover |
| Tooltip disappear | 0.2s | `.easeOut` | Hide on mouse exit |

---

## Dictation Overlay / Pill (v0.1)

Compact dark pill overlay, always-on-top on the same screen edge as the idle pill (bottom by default). This is the primary recording UI and must be polished from day one.

### Dimensions

- **Height:** 36px
- **Corner radius:** 18px (fully rounded)
- **Width:** Dynamic, fits content. Persistent dictation recording and cancelled/Undo use 7pt horizontal padding, matching the 7pt vertical inset, so cancel/stop and the countdown/Undo controls sit in the capsule hemispheres. Hold-to-talk recording keeps 16pt — it has no end circles and the compact dot+timer+waveform cluster already looked right at the wider inset. Bottom/Top command recording and processing-with-copy keep 16pt. On Left and Right the recording pill swaps its insets, so the 16pt hold-to-talk inset is at the top and bottom, and the sides use 7pt.
- **Position:** Same edge as the idle pill, centered along that edge, 12pt inside the visible frame. When top-anchored, the stack mirrors: pill on the edge, then live preview, load caption, and hover tooltip below it. On the Left or Right edge the persistent and hold-to-talk recording pills are vertical (~37×171pt for persistent: Cancel, timer, waveform, Stop, top to bottom). Command recording uses the same vertical pill. The live preview, load caption, and command card (prompt and selected text) sit in a column beside the pill, toward the screen center, and the Cancel/Stop tooltips line up with the pill end they describe. Undo, processing, no-speech, and error states keep their horizontal shapes.
- **Background:** `#1C1C1E` (system dark) at 95% opacity
- **Shadow:** 0 4px 12px rgba(0,0,0,0.3)

### States

**1. Recording**

```
┌──────────────────────────────────────────┐
│  [✕]  |||||||||||||||  0:03  [■]        │
│        ← waveform →   timer              │
└──────────────────────────────────────────┘

- [✕] Cancel button (SF Symbol: xmark.circle.fill, red tint)
  - Hover: brightens background (white 12% → 25%), icon fully opaque
- Waveform: 12 bars, animating to audio amplitude, white
- Timer: Recording duration (e.g., "0:03"), updates every second
- [■] Stop button (SF Symbol: stop.circle.fill, white)
  - Hover: red glow (red 30% background), 10% scale-up
- Tooltip on [✕]: "Cancel (Esc)"
- Tooltip on [■]: "Stop & Paste"
```

**2. Cancelled**

```
┌──────────────────────────────────────────┐
│  [countdown ring]  Cancelled  [Undo]    │
└──────────────────────────────────────────┘

- Countdown ring: 3-second circular progress, then auto-dismiss
- "Cancelled" label in secondary text color
- [Undo] button: re-opens recording state with buffered audio
- Dismisses after 3 seconds if no interaction
```

**3. Processing**

```
┌──────────────────────────────────────────┐
│                [merkaba]                 │
└──────────────────────────────────────────┘

- [merkaba]: Sacred geometry spinner — two counter-rotating equilateral triangles
  - Clockwise triangle: 3s full rotation, white 50% stroke
  - Counter-clockwise triangle: 3s full rotation (opposite), white 30% stroke
  - 6 vertex dots: 2.5pt core (white 80%) + 7pt blur glow, pulsing 0.6→1.0 over 1.5s
  - Center nexus: 3pt core (white 90%) + 10pt blur glow, pulsing 0.3→0.7 over 2s
  - Faint outer guide ring: white 8%, 0.5pt stroke
- Non-command processing uses the spinner alone unless the transient
  `"Still transcribing..."` hint is active after a repeated hotkey press.
  Command processing keeps spinner + "Applying command...".
- Cross-fades in from recording state via `.opacity` transition

**First-load caption.** If `.processing` is entered while the speech engine is
not ready, the coordinator arms a 600ms grace timer. If `.processing` is still
active after the grace, a compact floating capsule appears on the screen-facing side of the pill in
the same overlay panel; the pill stays anchored to its edge and its geometry does
not shift. The caption is separate from the inline `"Still transcribing..."`
hint so passive engine state and user-triggered processing feedback can
coexist.

- Copy: `Preparing speech engine…`
- First-ever install escalation: after 4s, add subcopy
  `First-time setup — this happens once`
- Subsequent cold launches never show subcopy
- Failure: `Couldn't load speech engine.` in `recordingRed`, then the normal
  error card appears after the brief failure caption
- Styling: `pillBackground.opacity(0.55)` fill,
  `pillBorder.opacity(0.6)` 0.5pt stroke, 8pt radius, 11pt rounded medium
  title, 9.5pt rounded regular subcopy
- Motion: 220ms ease-in-out opacity + 4pt upward offset; Reduce Motion uses
  opacity only
- Telemetry: one `dictation_first_load_caption_shown` event on appear and one
  `dictation_first_load_caption_duration` event on dismiss
```

**4. Formatting (AI Formatter refinement)**

```text
┌──────────────────────────────────────────┐
│             [seed of life]               │
└──────────────────────────────────────────┘
```

- Only entered when the AI Formatter is enabled and about to run on the
  transcript. Sits between Processing and Success; skipped entirely
  when the formatter is disabled.
- [seed of life]: Sacred geometry bloom — six coral petal circles
  growing in place from tiny vertex dots into a full Seed of Life,
  rotating continuously at ~10s/rev. Rendered by `FormatterVisualView`.
  - 6-fold symmetry matches the `.processing` Merkaba's six vertex
    lights so the cross-fade reads as "six things re-composing."
  - Petal outer edges reach `size * 0.44`, visually close to the
    Merkaba's outer-vertex radius of `size * 0.423` — same bounding
    ring on both states.
  - Color: `DesignSystem.Colors.accent` (warm coral), signaling a
    different kind of work than the white `.processing` spinner.
  - Phases: Bud (0 → 0.15s, dots ignite) → Bloom (0.15 → 1.00s,
    petals grow in place) → Hold (1.00s → ∞, flower rotates and
    breathes until the formatter returns).
- Pill size: same 46×46 as Processing — the state change is a
  hue/geometry evolution, not a resize.
- Triggered by the `.macParakeetAIFormatterDidStart` notification
  (posted from `DictationService.formatTranscriptIfNeeded`) which the
  `DictationFlowCoordinator` observes to promote the overlay state
  from `.processing` → `.formatting`. Terminal transitions
  (cancellation, success, error) take precedence — the coordinator
  only promotes when currently in `.processing`.
- For command sessions, falls back to a spinner + "Refining..." label
  so the visible command context continues to read during refinement.
- Reduce Motion: presents the fully-bloomed peak state statically.
- VoiceOver: "Refining transcript".

**5. Success**

```
┌──────────────────────────────────────────┐
│  [✓]  Pasted                            │
└──────────────────────────────────────────┘

- [✓] Checkmark (SF Symbol: checkmark.circle.fill, green tint)
- "Pasted" label
- Auto-dismisses after 1.5 seconds
```

**6. Error Card**

Errors use a wider rounded-rectangle card instead of the compact pill — distinct shape signals a different kind of information.

```
┌──────────────────────────────────────────┐
│                                          │
│  (⚠)  Speech Engine Not Ready           │
│       STT model failed to load.          │
│       Try restarting the app.            │
│                                          │
│                            [ Dismiss ]   │
│                                          │
└──────────────────────────────────────────┘

- Shape: RoundedRectangle (14px radius), not Capsule
- Width: 260px content (wider than pill)
- Icon: exclamationmark.triangle.fill in red, inside a tinted circle (red 15%)
- Two-line text hierarchy:
  - Title: 13pt semibold white (e.g., "Speech Engine Not Ready")
  - Subtitle: 11pt regular white 50% opacity (actionable hint)
- Dismiss button: capsule, white 10% fill, right-aligned
- Auto-dismisses after 5 seconds (no visible countdown)
- Dismiss button allows immediate dismissal
- Error messages mapped from technical to user-friendly categories:
  STT/CoreML/model   → "Speech Engine Not Ready"
  Microphone/audio  → "Microphone Unavailable"
  Permission/access → "Permission Required"
  No speech/empty   → "No Speech Detected"
  Clipboard paste   → "Copied to Clipboard"
  Not recording     → "Not Recording"
  Timeout           → "Transcription Timed Out"
  Memory/OOM        → "Out of Memory"
  Fallback          → "Something Went Wrong"
```

### Hover Tooltips

Tooltips use AppKit `NSTrackingArea` with `.activeAlways` because the pill is a non-activating `NSPanel`. Standard SwiftUI `.help()` modifiers and `.onHover` do not work on non-activating panels.

**Unified tooltip styling** (shared by idle pill and dictation overlay):
- Font: 14pt `.medium` (keys: 14pt `.semibold`)
- Text color: white 90%
- Key highlights (fn, Esc, ↵): pink tint `(0.85, 0.55, 0.75)` — stands out from white text
- Background: black 90% capsule fill with white 10% strokeBorder (0.5pt)
- Shadow: black 30%, radius 8, y-offset 4
- Padding: 20pt horizontal, 10pt vertical

Implementation pattern:
- `MouseTrackingOverlay` NSView layered on top of the pill
- `hitTest` returns `nil` for click passthrough (dictation overlay) or `self` for click-to-dictate (idle pill)
- `NSTrackingArea` with `.mouseMoved` + `.activeAlways` for precise hover detection
- Show/hide tooltip label (opacity toggle, not add/remove, to prevent resize jitter)
- Reserve space for tooltip text in the layout at all times

### Pill Window Properties

```swift
// NSPanel configuration for overlay pill
let panel = NSPanel(
    contentRect: rect,
    styleMask: [.borderless, .nonactivatingPanel],
    backing: .buffered,
    defer: false
)
panel.level = .floating
panel.isMovableByWindowBackground = false
panel.backgroundColor = .clear
panel.hasShadow = true
panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
```

---

## Meeting Recording Pill (v0.6)

Default-on floating pill that appears during meeting recording unless the user disables **Show floating meeting controls** in Settings. Uses the sacred-geometry Merkaba icon as the anchor. Clicking the pill opens the meeting recording panel. Shares its state (`MeetingRecordingPillViewModel`) with the **Meeting Recording Tile** on the Transcribe tab — both surfaces stay in sync because they bind to the same long-lived view model owned by `AppDelegate`.

### Layout

```
┌──────────────────────────────────────┐
│  [✿]  Recording  01:23:45  [■ Stop] │
└──────────────────────────────────────┘

- [✿]: Merkaba (sacred geometry) icon — animated rotating triangles
- "Recording" label
- Elapsed timer (HH:MM:SS)
- [■ Stop] button — stops recording and triggers transcription
```

### Behavior

- **Appears** when meeting recording starts (after permissions granted) if `showMeetingRecordingPill` is enabled
- **Starting** keeps pause/elapsed inactive and mute non-toggleable; Stop remains available and saves partial audio. When Start meetings muted is on, the live panel shows the muted mic control disabled until the microphone is ready.
- **Quit** during Starting capture offers End & Transcribe or Discard, matching Stop-during-start. Quit during the permission prompt still only cancels.
- **Persists** for the entire recording session while enabled — does not auto-dismiss
- **Click** anywhere on the pill opens the meeting recording panel
- **Stays visible** during concurrent dictation — dictation overlay appears separately
- **Hides** idle pill while visible (meeting pill replaces it)
- **Disappears** when recording stops (transitions to transcription in library)
- **Status menu fallback** exposes Stop Recording and Open Live Meeting Panel so hidden-pill recordings remain controllable

### Panel: `NSPanel` (non-activating)

Same `KeylessPanel` pattern as dictation overlay — never steals focus from the active app. `.floating` window level.

---

## Meeting Recording Panel (v0.6)

Floating panel opened from the meeting recording pill. Shows live notes, live transcript preview, live Ask chat, audio levels, and recording controls. Notes is the default tab.

### Layout

```text
┌──────────────────────────────────────────┐
│  Meeting Recording         01:23:45      │
│  🎤 ██████████░░░░   🔊 ████████░░░░     │
│  ──────────────────────────────────────  │
│  [Notes]   [Transcript]   [Ask · ●]      │
│                                          │
│  **Decision:** ship Friday               │
│  /action QA smoke test                   │
│                                          │
│  ──────────────────────────────────────  │
│  [■ Stop Recording]                      │
└──────────────────────────────────────────┘
```

### Components

- **Elapsed timer** — updates every second
- **Dual audio level meters** — mic and system audio levels (visual feedback that both streams are capturing)
- **Tabs** — Notes / Transcript / Ask, with ⌘1 / ⌘2 / ⌘3 shortcuts; Notes and Transcript are plain labels, Ask adds a streaming dot while `chatViewModel.isStreaming` and collapses that dot into the tooltip at narrow width
- **Notes pane** — plaintext editor with slash commands, debounced auto-save through `MeetingRecordingService.updateNotes(_:)`, soft-cap warning at 7,500 words, and lock-file crash recovery
- **Transcript pane** — scrolling live preview grouped into reading paragraphs, with one source label and timestamp per paragraph ([Me] = mic, [Them] = system audio); lag notice appears when preview chunks fall behind or are dropped. While listening, the empty state uses the slowly rotating seed-of-life. When live transcription is off (user opt-out or the live engine cannot preview), that mark sits still at rest pose with faded coral (no rotation or breathing pulse) so it does not read as "listening". Pause remains a full-color freeze of the living animation. "Live preview unavailable" (warm-up/runtime failure) keeps the living rosette. The Notes pane also keeps the living rosette because the meeting is still recording.
- **Ask pane** — live chat against the rolling transcript using the configured LLM provider; follow-up state is handed off after finalization
- **Mute control** — meeting-local microphone mute in the header, separate from pause (system audio keeps recording). Hidden until mute can be toggled, except when Start meetings muted armed the session: then it is visible and disabled during `.starting` and becomes tappable once the microphone is ready.
- **Stop button** — stops recording, triggers batch transcription, navigates to result
- **Meetings empty state copy** — one-line guidance: "For the cleanest separation between you and other participants, use headphones."
- Notes and Ask own their own bottom UI; the shared footer is hidden on those tabs. The final saved meeting transcript remains authoritative even if live preview lagged.

### Concurrent Operation (ADR-015)

During concurrent dictation + meeting recording:
- Meeting panel stays open and continues showing live preview
- Dictation overlay appears/disappears independently
- Both pills are visible simultaneously
- Menu bar icon follows priority: meeting > dictation > file transcription > idle

---

## Menu Bar (v0.1, updated v0.6)

### Menu Structure

```
┌────────────────────────────────┐
│  MacParakeet                   │
├────────────────────────────────┤
│  Start Dictation    (hotkey)  │
│  Record Meeting     (hotkey)  │
│  Open Window           ⌘O     │
├────────────────────────────────┤
│  Recent Transcriptions   ►    │
│  ├─ interview.mp3  (2m ago)   │
│  ├─ podcast-ep42.m4a  (1h)   │
│  └─ lecture-notes.wav  (3d)   │
├────────────────────────────────┤
│  Settings...           ⌘,     │
│  Quit MacParakeet      ⌘Q     │
└────────────────────────────────┘
```

- **Record Meeting** toggles meeting recording on/off. Label changes to "Stop Meeting" while recording is active.

### Menu Bar Icon

- **Idle:** Parrot outline (SF Symbol or custom asset), 18x18pt
- **Recording:** Parrot with red dot badge
- **Processing:** Parrot with spinner indicator

### Behavior

- Left-click opens the menu
- The menu bar icon is visible by default and can be hidden under Settings → System → Startup while the Dock icon remains available
- The two Startup toggles resolve their conflict symmetrically: enabling Menu bar only mode restores the menu icon, while hiding the menu icon turns Menu bar only mode off
- Restoring a hidden icon immediately reflects the current idle, recording, or processing state
- "Recent Transcriptions" submenu shows last 5 transcriptions with relative timestamps
- Clicking a recent transcription opens the main window to that transcription's detail

---

## File Transcription View (v0.1)

### Drop Zone (Empty State)

Premium double-border treatment with `MeditativeMerkabaView` centerpiece. Drag-over accelerates the merkaba and adds accent glow.

```
┌──────────────────────────────────────────────────────────┐
│                                                          │
│           ┌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┐      │
│          ┌┤                                       ├┐     │  ← double border
│          │╎         [merkaba spinner]              ╎│     │
│          │╎                                       ╎│     │
│          │╎    Drop audio or video file here      ╎│     │
│          │╎    MP3, WAV, M4A, FLAC, MP4, MOV, MKV╎│     │
│          └┤                                       ├┘     │
│           └╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┘      │
│                                                          │
│                     [Browse Files]                       │
│                                                          │
└──────────────────────────────────────────────────────────┘

Drop zone components:
- Outer thin solid border: 0.5pt, primary 6% (accent 30% on drag-over)
- Inner dashed border: 1.5pt, dash [8, 4], primary 15% (accentColor on drag-over)
- Accent glow fill: accentColor 4% (on drag-over only)
- MeditativeMerkabaView(size: 80): 6s revolution (constant), tintColor switches to .accentColor on drag; opacity 0.7 idle → 0.9 on drag (eased over 0.3s)
- "Browse Files" button: .borderedProminent style
- Supported formats text: caption, tertiary
- Drop zone height: 200pt (DesignSystem.Layout.dropZoneHeight)
- Open-panel type filters should guard `UTType(filenameExtension:)` results;
  supported extension strings can still produce `nil`.
```

### Embedded Audio Track Picker

After a local file/folder selection, FFmpeg reads container headers without
adding a new control or preference. This preflight does not create a Library
row or start STT. Exactly one audio track continues immediately with no new UI.
Two or more tracks present a compact sheet whose rows are named `Track N`,
enriched with language and default-state metadata when available.
Choosing a row starts transcription immediately; Cancel leaves no partial
transcription. For a batch, the sheet says that one choice applies to its
multi-track files; single-track files continue automatically. The picker never
appears for single-track files, URLs, podcasts,
dictation, or meeting capture, and it is not duplicated in Settings.

### Processing State

Uses `SpinnerRingView` plus phase-aware progress feedback.

```
┌──────────────────────────────────────────────────────────┐
│                                                          │
│                    [merkaba spinner]                     │
│                                                          │
│                "Preparing speech model..."              │
│                  [indeterminate bar]                     │
│                                                          │
│                    [error if any]                        │
│                                                          │
└──────────────────────────────────────────────────────────┘

- SpinnerRingView(size: 48, tintColor: .accentColor)
- Phase icon behind spinner:
  - Download phase: `arrow.down.circle`
  - Speech-model preparation phase: `cpu`
  - Transcription phase: `waveform`
- Progress text: body font, secondary color (`viewModel.progress`)
- Determinate progress bar shown only when the structured phase carries a fraction
- Speech-model preparation is indeterminate; Whisper explains that first-use
  Core ML optimization can take several minutes
- Error text: caption, red (if present)
```

### Result Display

```
┌──────────────────────────────────────────────────────────┐
│  [←]  interview.mp3                        ╭─45:12─╮    │  ← hover back button + duration pill
│                                            ╰───────╯    │
│  ─────────────◇───────────                              │  ← sacred geometry divider
│                                                          │
│  ┌──────┐                                                │
│  │00:00 │  Welcome everyone to today's product review.  │  ← timestamp with faint bg
│  └──────┘  We have three items on the agenda.           │
│  ┌──────┐                                                │
│  │00:08 │  First, let's look at the Q3 metrics          │
│  └──────┘  dashboard.                                   │
│                                                          │
│  [scrollable, selectable text with lineSpacing(3)]      │
│                                                          │
│  ──────────────────────────────────────────────────────  │
│  [Export .txt]  [Copy]                                  │
└──────────────────────────────────────────────────────────┘

Header:
- Back button: chevron.left in 24pt circle, hover effect (primary 8% bg, foreground brightens)
- Filename: headline font
- Duration pill: Capsule (primary 5%), fixedSize

Transcript:
- SacredGeometryDivider between header and content
- Timestamped segments: grouped by gaps (>500ms) or word count (15)
- Timestamp column: faint RoundedRectangle background (primary 3%), monospaced digit font
- Text: body font, selectable, lineSpacing(3)

Export bar:
- Export .txt + Copy buttons, bordered style
```

### Transcript Body Layout Rules

The Library "freeze at 100% CPU" bug (macOS 26) was a self-feeding SwiftUI
update loop in the timed transcript: a `LazyVStack` view cache re-measuring
and re-instantiating rows after a scroll, each row's `.textSelection(.enabled)`
platform overlay requesting another update, and hover re-dispatch after every
update keeping it alive. Rules that follow from it:

- Small transcripts render in a plain `VStack`; transcripts above the 400-row
  `TranscriptBodyLayout.nonLazyRowLimit` use `LazyVStack`. An unknown count
  stays lazy while the detached cache builds, avoiding an eager long-transcript
  first-open. Speaker turns are split into cards of at most 24 segments so a
  long single-speaker turn cannot defeat laziness. DEBUG launches can flip
  layout and row selection with `MACPARAKEET_DEBUG_TRANSCRIPT_LAZY` and
  `MACPARAKEET_DEBUG_TRANSCRIPT_SELECTION` to bisect a recurrence.
- Find navigation uses Return / Shift-Return, the chevrons, or Command-G /
  Shift-Command-G. It jumps to the matched line without animation. In lazy
  speaker-card layouts it first realizes the owning card, then reveals a
  separate line anchor, including for the card's first segment. New navigation,
  query/content changes, manual scrolling, closing Find, and leaving the pane
  cancel a pending jump.
- Do not put more AppKit platform views (representables, selectable text
  overlays) inside lazily measured rows than the row already has.
- `Tests/MacParakeetTests/Views/TranscriptTimestampedLayoutSmokeTests.swift`
  hosts the real view offscreen, scrolls it down and back, and fails if layout
  keeps re-running; hover itself cannot be simulated offscreen and stays a
  manual check.

### Timed Transcript Editing

A completed transcript with word timing exposes `Edit transcript` in the Timed
view. Editing mode keeps the existing speaker tools and adds line-owned text
and boundary actions:

- Each line's action menu offers `Edit text…`. The sheet shows the preserved
  start/end range, accepts a non-empty replacement, and keeps the draft open
  with an inline error when persistence fails.
- `Merge with previous` and `Merge with next` appear only for adjacent current
  lines with the same effective speaker assignment. A merge spans the first
  line's start through the last line's end.
- `Split segment` is unavailable for a text-edited line. The user can undo the
  text edit, split at an automatic word boundary, and edit the new lines.
- A persistent editing bar above the transcript scroll area groups the shared
  `Undo edit`, `Redo edit`, and `Reset edits` history with a prominent checkmark
  `Done` button. Done exits editing and clears selection; corrections are
  already saved by their existing actions. The scrolling header only offers
  `Edit transcript` / `Edit speakers` when editing is inactive.
- `Reset edits…` opens a confirmation alert before restoring the automatic
  transcript's text, speaker names/assignments, and segment boundaries. Cancel
  leaves edits intact; `Reset edits` confirms. Reset remains in correction
  history and can itself be reversed with `Undo edit`. A confirmation belongs
  to the transcript that opened it and is dismissed when switching transcripts.
- At narrow pane widths, selection and speaker-assignment tools move to a
  second row so history and Done remain visible without horizontal scrolling.
  In still narrower video split panes, selection and history use an `Edit
  actions` overflow menu below Done. This final layout stacks the controls so
  the menu never competes with Done for horizontal space.
- During playback, untouched text follows automatic word cues. A corrected or
  merged line highlights as one unit only while playback is inside its preserved
  time envelope; no word-level highlight is implied.
- The Text view and Timed view render the same effective corrected words. The
  legacy whole-transcript editor remains available only from Text view for
  content without safe timing and explains that its replacement is untimed.
- A completed timed transcript's Text view also has its own `Edit`, separate
  from Timed view's per-line menu. It turns each editable passage into a
  field: rewrite it or use its remove control to omit it. `Done` saves the
  session as one `reviseText` correction (empty result is a no-op); `Cancel`
  discards it. Outside that mode, Text view stays plain reading with normal
  selection and copy.

Retranscribing changes the automatic transcript fingerprint and resets manual
transcript edits rather than replaying stale ranges. The complete storage and
alignment decision is [ADR-031](adr/031-timed-transcript-corrections.md).

### Transcript AI Context Lifecycle

The release-readiness candidate prepares rich AI context off the main actor
from one immutable transcript revision and context mode. The view shares
in-flight preparation and cached results for that revision; send, quick prompt,
summary generation, and regeneration await valid context rather than sending
an empty/loading placeholder. Before provider submission, the request must
still match the active transcription ID, content revision, and mode.

Edits, reverts, metadata/content refreshes, transcription switches, and mode
changes invalidate stale prepared context; disappearing invalidates owned
context work. Late completion cannot replace current chat context or submit
the previous transcript. This is the context-loader contract, not a claim that
every media task is cancelled or that long-transcript hardware/UI QA has passed.
If the same transcript's revision or context mode changes while a prompt is
being prepared, the still-current action shows a retry notice without submitting
stale context. Navigation, disappearance, explicit cancellation, and replacement
actions remain silent. The notice uses the existing result-header error surface;
there is no automatic resubmission.

### Recent Transcriptions List

Appears below the drop zone when transcription history exists. Section header includes count badge.

```
┌──────────────────────────────────────────────────────────┐
│  Recent Transcriptions  (3)                              │  ← section header + count badge
│  ┌────────────────────────────────────────────────────┐  │
│  │ [🎵]  interview.mp3          ╭─Done ✓─╮           │  │  ← status-tinted icon + status pill
│  │       2 min ago · 24 MB · 45:12   ╰────────╯      │  │
│  ├────────────────────────────────────────────────────┤  │
│  │ [⚠️]  podcast.m4a            ╭─Failed ✗─╮          │  │
│  │       1h ago · 108 MB         ╰─────────╯          │  │
│  │                                Timeout err...      │  │  ← truncated error message
│  ├────────────────────────────────────────────────────┤  │
│  │ [🎵]  lecture.wav             ╭─Done ✓─╮           │  │
│  │       3d ago · 12 MB · 1:02:15 ╰───────╯          │  │
│  └────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────┘

Row anatomy:
- Status-tinted icon square: 32×32pt rounded rect (cornerRadius 6) with tinted fill
  - Completed: waveform icon, successGreen 10% bg / successGreen fg
  - Processing: rotating arrows, accentColor 10% bg / accentColor fg + SpinnerRingView in pill
  - Error: exclamationmark.triangle, statusDenied 10% bg / statusDenied fg
  - Cancelled: xmark, primary 5% bg / secondary fg
- Two-line content: filename (body, primary) + metadata (relative time · file size · duration)
- Status pill: Capsule with tinted fill (color 10%) + icon + label
  - "Done" (checkmark, successGreen), "Processing" (merkaba spinner, accentColor),
    "Failed" (xmark, statusDenied), "Cancelled" (minus, secondary)
  - Error rows show truncated errorMessage (9pt, tertiary) below pill
- Hover: subtle background tint (rowHoverBackground)
- Row separators: hidden
- List maxHeight: 260pt
- Clicking a row navigates to TranscriptResultView
```

---

## Settings (v0.6)

Settings open in the content area when "Settings" is selected in the sidebar. The current information architecture is a four-tab shell with a persistent header, search field, and status-aware tab badges:

At compact widths, search moves below the tabs while keeping its text and focus. The microphone status explanation wraps below the heading and input controls; the controls move below the heading when needed. These rows must fit with the sidebar visible at the main window's minimum width.

- **Capture** — A shared microphone strip above the Dictation / Transcription / Meetings workflow picker. Only the selected workflow card is shown; search navigates to the matching workflow. The persisted tab raw value remains `modes` for compatibility. The Meeting Recording card groups reminders and start/stop automation under a "Reminders and automation" subsection as independent on/off controls: a default-off Beta "Remind me to record meetings" toggle (`AppFeatures.meetingActivityDetectionEnabled = true`; prompt-only, recording starts only when the user chooses Record in the reminder; ADR-024), followed by a calendar-driven "Start recording automatically" adaptive row (requests Calendar access in context, then becomes a plain on/off toggle that reveals an elevated sub-panel — matching the "Also save meetings to a folder" disclosure — holding the `.notify` vs `.autoStart` mode segmented control plus the reminder, event-filter, and per-calendar controls; `.off` is the toggle's unchecked state; `AppFeatures.calendarEnabled = true`), and an activity-driven "Stop recording automatically" toggle (`AppFeatures.meetingAutoStopEnabled = true`). All three use the same toggle idiom so the controls read as one family. Per-event skip (#609 / F48) is not a Settings list; it lives on Upcoming rows and the auto-start toast. Below the floating-controls toggle sits a meeting-end pair: **Open app when meeting ends** (default on; off preserves the user's focus and workspace while the meeting completes, including an in-place refresh of its already-open detail) and **Notify when transcript is ready** (default on; a quiet-completion chime plus a banner only while backgrounded, disabled while auto-open is on without changing its saved value — see F47 in `spec/02-features.md`). The meeting folder disclosure distinguishes complete managed meeting artifacts from the selected-format file saved to the chosen folder, shows the resolved managed-artifact path, and warns when the chosen folder is unavailable or not writable. TXT and Markdown additionally expose independent toggles for one timestamp per reading paragraph, speaker labels, and meeting details; those toggles affect only the folder copy.
- **Engine** — One Speech Engine card with the primary engine tiles and an inline optional recordings/files override, followed by per-engine model/language controls and local model status/management.
- **AI** — Optional provider setup for summaries, transcript chat, prompt actions, and live Ask.
- **System** — Appearance; a Startup card with Launch at login, Hide menu bar icon, and Menu bar only mode; permissions; storage; updates; privacy/telemetry; onboarding reset; about; and fenced Reset & Cleanup actions.

`SettingsRootViewModel` owns active-tab persistence and search state. `SettingsSearchIndex` provides cross-tab search results and includes calendar entries while `AppFeatures.calendarEnabled` is `true` (currently enabled; they surface once Calendar access is granted), and hides them when the flag is off. Voice-profile search follows the current Settings visibility: stored voices or a failed store read keep management discoverable even when enrollment is disabled; Remember speakers requires both enrollment availability and speaker detection. Voice profiles load at the Settings root so search works before the meeting card opens. The legacy card sketches below are retained only as historical content references; their grouping is not the current v0.6 IA.

### General (v0.1)

```
┌───────────────────────────────────────────────────────────┐
│  GENERAL                                                  │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  Launch at login              [toggle: OFF]              │
│  Menu bar only                [toggle: OFF]              │
│  (Hide dock icon, access via menu bar only)              │
│                                                           │
└───────────────────────────────────────────────────────────┘
```

### Dictation (v0.1)

```
┌───────────────────────────────────────────────────────────┐
│  DICTATION                                                │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  Push to talk                [fn Fn        ▾]          │
│  (Hold to dictate, release to stop)                       │
│                                                           │
│  Hands-free mode             [fn          ▾]          │
│  (Tap to start, tap again to stop)                       │
│                                                           │
│  Silence threshold            [──●──────── 2.0s]        │
│  (Auto-stop after this much silence)                     │
│                                                           │
│                                                           │
└───────────────────────────────────────────────────────────┘
```

### Vocabulary

Vocabulary leads with Word corrections and Text snippets, followed by Backup &
Restore. Both managers and backup actions are available in Raw and Clean modes.
Managing saved vocabulary never changes the processing mode. The page explains
that word replacements apply in Clean mode and to meeting transcripts; text
snippets expand in Clean mode. Recognition boosting is separate: when the
selected engine supports it and it is enabled, enabled words without a
replacement boost recognition in any mode. Once the words have loaded, the
saved-word count line also shows the current recognition status, with its
detail on hover.

Processing mode, Voice Return, and Clean processing options follow the saved
vocabulary controls. The Clean processing guide describes the existing ordered
steps without duplicating the management buttons. Raw/Clean processing semantics
are unchanged.

Export remains available without relying on cached word/snippet counts. The
export service reads the actual records and reports a failure if they cannot be
read; an empty export is valid. Backup actions wait for service initialization
and any active import/export. An export stays active through the save panel and
the file write, and ends as exported, cancelled, or failed; the view model
ignores a second backup operation until then. Import policies and replace-all
protections are unchanged.

### Transforms (ADR-022)

The Transforms sidebar item is visible when `AppFeatures.transformsEnabled` is true. It manages saved selected-text rewrites backed by `.transform` prompt rows.

```
┌───────────────────────────────────────────────────────────┐
│  TRANSFORMS                                      [+ New]   │
│  Rewrite selected text anywhere with a hotkey.             │
│                                                           │
│  ┌─ Polish ────────────────────────────────  ⌥1  [Edit] │
│  │ Make selected text clearer in your voice.              │
│  └───────────────────────────────────────────────────────┘
│  ┌─ Distill ───────────────────────────────  ⌥2  [Edit] │
│  │ Compress to signal and remove noise.                  │
│  └───────────────────────────────────────────────────────┘
│  ┌─ Decide ───────────────────────────────  ⌃⌥3  [Edit] │
│  │ Turn discussion into a decision-ready note.            │
│  └───────────────────────────────────────────────────────┘
│                                                           │
│  HISTORY                                                  │
│  Recent runs with source app, timing, input/output preview │
└───────────────────────────────────────────────────────────┘
```

- Built-ins are `Polish`, `Distill`, and `Decide` with default `Control-Option-1`, `Control-Option-2`, and `Control-Option-3` bindings.
- A Transform is active when it has a shortcut; there is no second user-facing global enable toggle.
- The editor validates shortcuts against dictation, meeting, duplicate Transform bindings, bare keys, and hostile Option-letter dead-key combos.
- The floating Transform progress pill owns running/cancel/error state. The target app remains focused; MacParakeet does not show an inline preview before replacement.
- Local Transform history is user data. It may contain selected text and output; telemetry and `llm_runs` do not duplicate that content.

### Custom Words Management

Vocabulary > Word corrections > Manage words opens a 640 × 560 sheet with a title,
recognition-support detail, and Done button. Search matches both words and
replacements. The grouped list shows the word, replacement or exact-spelling
hint, an enable switch, and an individual delete action. The Add Rule form
follows the list. Each opening clears the previous search. Matching, counts,
and selection use the same query with surrounding whitespace trimmed. The search
field's clear control remains available when there are no matches.

A load failure appears beside the list with Retry, never as “No custom words
yet.” The last successfully loaded rows remain visible, with mutations disabled
until a successful retry. If the list is retained and the search matches
nothing, it shows “No matches”, including after a failed reload. An
unconfigured manager shows a loading state; only a successful empty read can
show the empty-dictionary prompt, and a failed initial load with no rows stays
banner-only. Read errors are separate from Add Rule validation errors.

**Bulk deletion:** one quiet Select… action appears beside the rule count.
It enters selection mode without adding persistent checkboxes to the normal
view. Selection mode replaces enable switches with checkboxes, hides individual
trash actions and the Add Rule form, and reuses the list header for Select all,
the selection count, Delete…, and Cancel. Keep that header reachable while
scrolling large lists. Select all indicates none, some, or all selected.

- A row's checkbox and label form one selection target. Selecting a rule never
  toggles its enabled state.
- Select all operates on matching rules, including disabled entries. An empty
  match set cannot initiate deletion. Changing search clears selection and any
  unconfirmed request, preventing deletion of hidden rows.
- Delete… opens a confirmation with the exact count. Cancelling the confirmation
  preserves selection. Cancel leaves selection mode without deleting anything.
- During deletion, prevent repeated actions, word mutations, and sheet dismissal.
  Success returns to the normal list. Failure preserves the list and selection
  and shows an error beside the list, where it remains visible in selection mode.
- Exiting the sheet clears transient selection and unconfirmed requests.

See the [selected-word deletion contract](contracts/custom-word-deletion.md)
for transaction and confirmation-snapshot guarantees, and the
[approved interaction study](../docs/plans/2026-09-07-issue-882-bulk-delete.md)
for the current/proposed HTML comparison. This is development behavior until
included in an app release.

### Text Snippets Management (v0.2)

```
┌───────────────────────────────────────────────────────────┐
│  ← Processing    TEXT SNIPPETS                           │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  🔍 Search snippets...                       [+ Add]     │
│                                                           │
│  ┌─────────────────────────────────────────────────────┐  │
│  │  Say...        Expands to...           Uses  On     │  │
│  │  ─────────────────────────────────────────────────  │  │
│  │  my address    123 Main St, Suite 4... 42    [✓]    │  │
│  │  my signature  Best regards, Dan Moon  18    [✓]    │  │
│  │  my calendly   calendly.com/you/30...  7     [✓]    │  │
│  │  intro email   Hey, would love to...   12    [✓]    │  │
│  └─────────────────────────────────────────────────────┘  │
│                                                           │
│  Say a trigger phrase while dictating and it expands     │
│  automatically. Use natural phrases, not abbreviations.  │
│                                                           │
└───────────────────────────────────────────────────────────┘

- Expansion column truncated with ellipsis, full text on hover/click
- "Uses" column shows use_count, sortable
- Same enable/disable and delete patterns as Custom Words
```

### Storage (v0.1 + v0.3)

```
┌───────────────────────────────────────────────────────────┐
│  STORAGE                                                  │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  [x] Save audio recordings                               │
│  (Controls whether dictation audio is saved to disk)     │
│                                                           │
│  [x] Keep downloaded YouTube audio                        │
│  (Enabled by default. If off, URL audio is deleted        │
│   after transcription completes.)                         │
│                                                           │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  STATISTICS                                              │
│  Total dictations:            32                         │
│  Total transcriptions:        5                          │
│  YouTube downloads:           4 files • 182.1 MB         │
│  Audio storage used:          48.2 MB                    │
│  Database size:               1.2 MB                     │
│                                                           │
│  ─────────────────────────────────────────────────────    │
│                                                           │
│  [Clear All Dictation History]                           │
│  [Clear Downloaded YouTube Audio]                        │
│  (These actions cannot be undone)                        │
│                                                           │
└───────────────────────────────────────────────────────────┘
```

### Speech Engine and Recordings/Files Override (v0.6)

```text
┌───────────────────────────────────────────────────────────┐
│  SPEECH ENGINE                                            │
│  ─────────────────────────────────────────────────────    │
│  Your selected engine handles dictation, meetings,        │
│  recordings, and files.                                   │
│                                                           │
│  [ Parakeet ] [ Nemotron Beta ] [ Whisper ] [ Cohere ]      │
│                                                           │
│  ─────────────────────────────────────────────────────    │
│  ▸ Advanced transcription                                 │
│    Optionally use a different engine for recordings &     │
│    files.                                                 │
└───────────────────────────────────────────────────────────┘
```

- The primary tiles control the live speech route. With the override off, this engine handles dictation, meeting preview, authoritative post-meeting transcription, and file/media/URL/retranscription jobs.
- The recordings/files override is progressive disclosure at the bottom of the card. `Advanced transcription` is collapsed by default; its summary says whether recordings and files inherit the selected engine or use an override. This keeps the normal one-engine setup legible without hiding an active split.
- Expanding the disclosure explains that one selected engine handles everything by default, then offers an inline `Recordings & files` menu. Its inherited option is named dynamically, for example `Same as Parakeet`. Choosing another eligible engine persists an override for the authoritative pass after meetings stop and for file/media/URL/retranscription jobs; it loads lazily and does not replace the live engine. Choosing the live engine from this menu collapses back to the inherited option.
- When the two routes differ, the card subtitle names both engines, the live tile carries a filled `Live` chip, and the recordings/files tile carries an outlined `Recordings` chip. Relevant per-engine model cards add their route context.
- Settings search results for the recordings/files engine expand the disclosure and scroll directly to it.
- When meeting preview and final routes differ, the recording panel attributes both. When preview is absent from the speech plan — the user turned live transcription off, or the live engine cannot preview — the panel says "Live transcription is off" and confirms audio is recording for transcription after stop. In that Transcript empty state the seed-of-life sits still and faded rather than spinning. A later live-preview failure uses the separate "Live preview unavailable" waiting state and keeps the living rosette. Settings explains that the live transcription toggle and Start meetings muted both apply to the next recording.
- Engine picker options: Parakeet (default), Nemotron Beta, Whisper, and Cohere.
- Whisper language picker is shown for the Whisper path. `Auto-detect` stores no explicit language; specific languages are normalized before saving.
- Cohere language picker is shown for the Cohere path. Cohere has no auto-detect; `nil` falls back to English and explicit choices store supported primary subtags such as `en`, `ja`, or `zh`.
- Status pill states: `Unknown`, `Checking`, `Ready`, `Not Loaded`, `Not Downloaded`, `Downloading`, `Repairing`, `Failed`.
- `Repair` retries Parakeet model download/initialization with bounded backoff.
- `Download` explicitly downloads the configured Whisper model into `~/Library/Application Support/MacParakeet/models/stt/whisper/` or Cohere Transcribe into `~/Library/Application Support/MacParakeet/models/stt/cohere-transcribe/`.
- Switching engines is disabled while STT work is queued/running or an active meeting recording holds a speech-engine lease.

### Permissions (v0.1)

Permission badges use pill-shaped capsules with tinted fill, matching the onboarding style:

```
Microphone          ╭─✓ Granted─╮    ← green tinted capsule
                    ╰───────────╯
Accessibility       ╭─✗ Not Granted─╮  ← red tinted capsule
                    ╰───────────────╯

Pill anatomy:
- Icon: checkmark.circle.fill (granted) or xmark.circle.fill (not granted), 10pt
- Text: "Granted" or "Not Granted", caption2
- Color: statusGranted (green) or statusDenied (red)
- Background: Capsule with color at 10% opacity
```

### Version Footer

Centered at the bottom of the settings form:
- `SpinnerRingView(size: 16, revolutionDuration: 8.0, tintColor: .secondary)` at 50% opacity
- "MacParakeet {version}" in caption, tertiary color

### Onboarding

Button to re-run onboarding flow: "Run Onboarding Again..."

The first-run window follows [ADR-005](adr/005-onboarding-first-run.md): Welcome,
Permissions, Try It, and Ready. Try It has a hotkey rehearsal phase and a real
dictation phase. Loading and inactive practice boxes may use compact fixed
heights; model-setup failures use their content's intrinsic height in either
phase so the heading, explanation, recovery tips, and Retry / Open Settings
buttons do not overlap adjacent content. The step body scrolls while navigation
and Skip remain in the footer.

Synthetic native hosting tests can validate these view states and geometry.
They do not establish physical hotkey behavior, microphone or Accessibility
permission prompts, real-model readiness, cross-app paste, or VoiceOver support.
The [October audit](../docs/audits/2026-10-02-app-audit/gui-onboarding.md) records
the verified states and outstanding end-to-end qualification.

---

## Prompts

Prompts are set-up-once configuration, so they are managed where they run
rather than from a sidebar destination of their own:

- **Transcript prompts** generate outputs from completed meeting, file, podcast
  and video transcripts. Their manager opens as a sheet from the **Library**
  header **Prompts** button (the primary home, since Library lists every
  transcript they run on), from **Manage Prompts** in a transcript's generation
  popover, and from **After each meeting → Prompts** in Meetings.
- **Live Ask** questions are reusable questions for ongoing meetings, using the
  existing QuickPrompt model and manager. They are managed from the Meetings
  **Meeting Prompts** section and from the live Ask pane.

v0.8.0 through v0.8.7 exposed both managers from a sidebar **Prompts**
destination; that destination was removed because neither kind of prompt
applies to dictation and neither is a daily destination.

**Transforms** remains its existing self-contained selected-text rewrite
surface. Transcript management does not expose Transform rows, including
creation and Trash. Stored categories, versions, metadata and CLI commands remain
compatible. The AI Formatter's transcript and dictation prompts stay in
Settings → AI beside the switches they configure.

Transcript prompt lists retain search and optional collection filtering. **New
prompt** creates a transcript prompt; **Manage collections** opens collection
creation, renaming, reordering and deletion. Built-in provenance is shown on rows,
without redundant Result/Transform category badges. No search matches is a filter
empty state, not a claim that the user has no custom prompts.

The Meetings **After each meeting → Prompts** entry reuses transcript management;
Live Ask management reuses the same question manager from the Meeting Prompts
section and the live Ask pane. Meetings remains the place to use live questions and choose automatic
post-meeting outputs. The **After each meeting** chips read and write
`Prompt.autoRuns(for: .meeting)` via `PromptRepository.setAutoRun(id:source:.meeting)`,
gated by current `prompt_label_policies` availability for an unlabeled recording.
They do not persist auto-run in legacy `prompt_meeting_policies`. Hidden prompts
stay off the card; other transcription sources keep their own auto-run bits.
All entries receive their configured repositories and
editing services. Collections organize transcript/Transform instruction records;
recording labels classify recordings and gate availability. Live Ask retains its
existing question groups and pinning, without a collection migration. Auto-Run
help uses native help so it is not clipped and does not intercept clicks.

The editor retains Markdown source/preview, notes-context opt-in, collection
assignment, model override, and collapsed generation settings. **Version history**
retains version metadata, text/settings comparisons, and restore-as-new-version.
Restoring requires explicit confirmation; cancelling ordinary edits does not
silently discard or restore a version. Deleted prompts remain recoverable.

Generation settings use the effective provider and model, including any prompt
model override. The collapsed summary distinguishes inherited AI settings from
explicit overrides. **Use AI settings** shows the current provider/model; the
model chooser retains custom-ID entry when model discovery is unavailable.
Opening and saving an untouched editor preserves inheritance rather than saving
displayed defaults as explicit values.

Controls reflect what the integration sends and identify unverified custom
endpoint support. Known model/provider restrictions and setting combinations apply before save; inherited values are
identified as app or provider defaults. Unknown defaults and model limits are
not presented as exact numbers. Existing unsupported overrides remain visible
with an explanation and an explicit removal action. Custom compatible endpoints
retain manual configuration with an unverified-support explanation. Reasoning
controls are unavailable when the adapter cannot send them. The same effective
model drives run-screen compatibility feedback and request resolution.

Gemini 3 inherited prompt sampling uses the provider default instead of injecting
the app's legacy temperature. Explicit settings and historical execution receipts
remain intact. This does not introduce a separate global numeric settings layer
or change the Transforms editor.

Availability and automatic generation are separate controls. **All transcriptions**
is the common default; selected labels permit any matching transcription,
independent of its source. Source-aware auto-run only runs an available prompt.
Explain both settings together in ordinary language so the user can understand
why a prompt is offered and when it runs. Existing detailed CLI policy exceptions
must survive edits that do not change availability. Rules that the simple picker
cannot represent are shown as **Custom availability rules**; choosing All
transcriptions or a label explicitly replaces those rules on Save. The prompt,
its version and edited availability commit atomically. Visibility and source auto-run
remain in the manager; Transform shortcuts remain in the Transforms editor.
Collection ordering remains in Manage collections. Prompt ordering and running-label
metadata are preserved by edits; this layout does not add prompt duplication,
prompt-reordering controls, or a running-label editor.

## Discover (v0.4)

A curated content feed displayed as a sidebar item with a full-page content view. Discover surfaces tips, quotes, affirmations, and sponsored items fetched from a remote JSON feed (`macparakeet.com/api/discover.json`) with local cache fallback and a bundled default. Visibility and the launch fetch are gated by Settings → System → Appearance → **Show Discover in the sidebar** (`showDiscover`, default on). When launched with the preference off, the card is omitted and `DiscoverService` is not configured, so launch makes no request to the feed endpoint.

While enabled, the feed refresh starts at app launch or on re-enable, not by
selecting this page, and remains independent of the telemetry setting. Turning
Discover off cancels cache-load, refresh, and rotation tasks and clears the
displayed feed. Late completions cannot publish content or revive cancelled
work, including across rapid disable/re-enable transitions. Bounded local cache
I/O already queued may finish; disabling does not erase the on-disk cache.
Neither this setting nor telemetry opt-out is a global network switch.

### Sidebar Card

The Discover item is **not** part of the regular sidebar `List`. When `showDiscover` is on, it renders as a pinned card below the sidebar list via `.safeAreaInset(edge: .bottom)`. This keeps it visually distinct and always visible regardless of scroll position. Turning the preference off hides the card and, if Discover is the active detail pane, falls back to Transcribe.

```
┌──────────────────┐
│  Sidebar List     │
│  ────────────     │
│  🎤 Transcribe   │
│  🕒 Dictations   │
│  📖 Vocabulary   │
│  💬 Feedback     │
│  ⚙ Settings      │
│                   │
│  ─── pinned ───   │  ← safeAreaInset(edge: .bottom)
│  ┌──────────────┐ │
│  │ [icon] Title  │ │  ← DiscoverSidebarCard
│  │  (2-line max) │ │
│  └──────────────┘ │
└──────────────────┘

Card anatomy:
- 28×28pt accent-tinted icon square (item.icon or "sparkles" fallback)
- Title: caption.weight(.semibold), 2-line limit
- Background: accentLight when selected, surfaceElevated on hover, clear otherwise
- Accent strokeBorder (0.5pt, 40%) when selected
- Tooltip: item.body
- Rotates through feed items every 30 seconds
```

### Content View

Full-page scrollable feed rendered when the Discover sidebar item is selected. Uses the standard `DesignSystem.Animation.contentSwap` transition.

```
┌──────────────────────────────────────────────────────────┐
│  Discover                                                │
│  ───                                                     │  ← accent underline
│  Intro text...                                           │
│                                                          │
│  ┌────────────────────────────────────────────────────┐  │
│  │  Title                                    [copy]   │  │  ← hover-reveal copy button
│  │  Body text...                                      │  │
│  │  — Attribution                                     │  │
│  │  [Verify ↗]                                        │  │  ← HTTPS links only
│  │                               [watermark icon]     │  │
│  └────────────────────────────────────────────────────┘  │
│                                                          │
│  ┌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┐  │
│  ╎  Share your thoughts                               ╎  │  ← dashed border card
│  ╎  [text editor]                    [Submit Thought]  ╎  │
│  └╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌┘  │
└──────────────────────────────────────────────────────────┘

Content types (DiscoverContentType):
- tip: bodyLarge font, lightbulb.fill watermark
- quote: serif font (italic), quote.bubble watermark
- affirmation: rounded font, sparkles watermark
- sponsored: bodyLarge font, custom icon, "Learn More" link text

Card features:
- Hover: accent border (20%), elevated shadow
- Copy button: copies title + body + attribution to clipboard
- External links: HTTPS-only, opens in default browser
- Text selection enabled on all text
```

### Thoughts Submission

Users can submit suggestions via a text form at the bottom of the feed. Submissions POST to `macparakeet.com/api/discover-thoughts` with system info (app version, build, macOS version, chip type). Success shows a confirmation banner that auto-dismisses after 4 seconds.

### Components

| Component | Location | Role |
|-----------|----------|------|
| `DiscoverView` | `Views/Discover/` | Full content view (card list + thoughts form) |
| `DiscoverSidebarCard` | `Views/Discover/` | Pinned sidebar preview card |
| `DiscoverViewModel` | `MacParakeetViewModels/` | Feed state, sidebar rotation (30s timer), cache + refresh |
| `DiscoverService` | `MacParakeetCore/Services/` | Feed loading: cache → bundled fallback → empty. Background refresh from remote. |
| `DiscoverThoughtsService` | `MacParakeetCore/Services/` | POST user thoughts to private endpoint |
| `DiscoverItem` / `DiscoverFeed` | `MacParakeetCore/Models/DiscoverContent.swift` | Data model (Codable, versioned feed with `featuredIndex`) |

### Data Flow

```
App launch
  showDiscover == false → DiscoverViewModel.cancelDiscover(); no service, no request
  showDiscover == true  → DiscoverViewModel.loadCached() → DiscoverService reads disk cache (or bundled fallback)
                        → DiscoverViewModel.refreshInBackground() → DiscoverService fetches remote JSON, writes cache
                        → Sidebar card rotates through items every 30s
Toggle off  → cancel in-flight load/refresh/rotation and drop the feed
Toggle on   → setupDiscoverContent() again (no relaunch)
```

---

## LLM Markdown Content

`MarkdownContentView` is the single presentation boundary for generated
assistant content in Prompt Results, saved Chat, and live Ask. It renders the
same CommonMark/GFM subset on every surface, including nested lists, static
checked/unchecked task items, fenced code, and horizontally scrollable tables.
The surrounding pane owns vertical scrolling; wide Markdown blocks must not
expand the transcript detail or live-meeting panel.

Static and streaming content share a serial snapshot renderer. Each appearance
subscribes afresh and receives the latest content; only the newest pending
snapshot is retained while parsing. Closing or hiding a pane cancels its
consumer, and a cancelled parse cannot publish over a replacement renderer.
Returning to the pane must continue rendering new snapshots.

Saved-result panes keep their actions above the scrolling content; actions wrap
when the detail pane is narrow. In edit mode, the native text editor owns
scrolling and expands with the available pane height. Do not place that editor
inside another vertical scroll view.

Saved Chat retains every streamed token but coalesces message-list publication
at a 33 ms cadence. Successful completion publishes the entire response before
clearing streaming state. Stop and failure discard partial responses; navigation
keeps the existing detached-conversation persistence rules.

Generated Markdown remains read-only and selectable. Task boxes communicate
their checked state but are not controls. Headings and table cells preserve the
renderer accessibility structure. Fonts and colors map to `DesignSystem` and
must remain appearance-aware.

Treat rendered model output as untrusted presentation data:

- image loading is disabled, including remote, local-file, bundled, and data URL
  sources;
- only `http` and `https` links may be handed to the system browser;
- activation of `file:`, `javascript:`, custom schemes, and relative
  destinations is discarded;
- raw HTML does not create a web view or executable embedded content;
- Copy Result and full-result exports continue using the original Markdown
  source. Table-only Copy and Download use the renderer's normalized Markdown
  for that table.

---

## Design System

All design tokens are centralized in `DesignSystem.swift` (`Views/Components/DesignSystem.swift`). A debug-only `DesignSystemGalleryView` (`#if DEBUG`) renders every token in one preview canvas — open it from Xcode when auditing for drift.

### Buttons

Buttons use the `parakeetAction(_:)` modifier (in `Views/Components/ParakeetActionStyle.swift`) to express *intent* at the callsite, not styling primitives. This replaced ad-hoc `.buttonStyle(.bordered) + .tint(...)` composition.

| Role | Treatment | Usage |
|------|-----------|-------|
| `.primary` | bordered, brand coral tint | Primary action, non-prominent placement |
| `.primaryProminent` | borderedProminent, brand coral tint | The single highest-priority CTA on a sheet/surface |
| `.secondary` | bordered, system label tint (neutral) | Default action weight; most chrome |
| `.destructive` | bordered, system red tint | Irreversible action, non-prominent |
| `.destructiveProminent` | borderedProminent, system red tint | Highest-priority irreversible action (e.g. "Delete account?") |
| `.subtle` | borderless, secondary label color | Inline links, dense rows |

Hard rules — coral is brand, not chrome:

- One `.primary*` per surface. If you have two equally-weighted CTAs, both are `.secondary`.
- Pair `.destructive*` with `Button(role: .destructive)` so VoiceOver carries the role too.
- Never re-tint the SwiftUI environment with `.tint(coral)` at NSHostingView roots or sheet wrappers — `parakeetAction` is the only place coral cascades from. Cascading tint overrides destructive role styling and erases the hierarchy `parakeetAction` exists to provide.

### Colors

| Token | Value | Usage |
|-------|-------|-------|
| **Brand** | | |
| `accent` | warm coral-orange (`#E86B3B` light / `#FF8A5C` dark) | The single primary CTA per surface, recording state, brand mark |
| `accentLight` | coral 92% / coral 12% | Hover/selection backgrounds tied to accent |
| `accentDark` | deeper coral | Pressed states, accent variants |
| **Surfaces** | | |
| `background` | warm off-white / near-black | App-level background |
| `surface` | white / dark gray | Cards, sheet content |
| `surfaceElevated` | warm cream / lighter dark | Elevated surfaces, hover targets |
| `cardBackground` | white / dark gray | Card body fill |
| `rowHoverBackground` | warm cream / primary 6% | List/row hover state |
| **Text** | | |
| `textPrimary` | near-black / white | Primary copy |
| `textSecondary` | mid-gray | Subtitles, captions |
| `textTertiary` | light-mid gray | Disabled, hints |
| `tintNeutral` | system label color | `.secondary` button tint (coral-free chrome) |
| **Semantic** | | |
| `successGreen` | green | Confirmations, completion |
| `warningAmber` | amber | Cautions, "catching up" |
| `errorRed` | red | Destructive actions, errors |
| **Lines** | | |
| `border` | warm gray / mid-dark gray | Card borders, dividers |
| `divider` | softer warm gray | Inline dividers |
| **Pills & overlays** | | |
| `pillBackground` | black 70% | Dictation/idle pill backing |
| `pillBorder` | white 15% | Pill stroke |
| `recordingRed` | `.red` | Recording indicator dot |
| `meetingPillBackground` / `meetingPillBackgroundHover` / `meetingPillStroke` / `meetingPillStrokeHover` / `meetingPillText` / `meetingPillBadgeBackground` | dark-on-dark variants | Floating meeting recording pill |
| **Sacred geometry** | | |
| `sacredGlow` | green | Bloom highlight on completion animations |
| `sacredStem` | deeper green | Stem/anchor in sacred geometry |
| **Other** | | |
| `playbackTrack` | primary 8% | Audio scrubber track |
| `playbackFill` | `.accentColor` | Audio scrubber fill |
| `youtubeRed` | `.red` | YouTube source badge |
| `speakerColors` | 6-color palette (blue, purple, teal, amber, red, green) | Speaker diarization, accessed via `speakerColor(for:)` |
| `contentBackground` | `NSColor.textBackgroundColor` | Sidebar / list content backing |

### Typography

All families use `.system` with `.rounded` design on headlines for warmth.

| Token | Style | Usage |
|-------|-------|-------|
| `heroTitle` | 28 / bold rounded | Sheet/page hero titles |
| `pageTitle` | 22 / semibold rounded | View-level titles, large summary values |
| `sectionTitle` | 17 / semibold | Section headers |
| `bodyLarge` | 15 | Form fields, prominent body |
| `body` | 14 | Default body, transcript text |
| `bodySmall` | 13 | Subtitles, secondary copy |
| `caption` | 12 | Hints, labels |
| `micro` | 11 | Metadata, fine print |
| `timestamp` | 12 monodigit | Times |
| `duration` | 11 monodigit | Duration pills, file sizes |
| `meetingPillStatus` | 13 semibold | Meeting recording pill status text |
| `meetingPillBadge` | 10 medium monospaced | Meeting pill badge text |
| `meetingPillCheckmark` | 24 semibold | Meeting completion checkmark |
| `dictationOverlayTerminalLabel` | 9.5 medium rounded | "More audio pls" label inside the no-speech terminal pill |

### Spacing

| Token | Value | Usage |
|-------|-------|-------|
| `xs` | 4pt | Inline element gaps |
| `sm` | 8pt | Related element spacing |
| `md` | 16pt | Standard content padding |
| `lg` | 24pt | Section gaps |
| `xl` | 32pt | Major section separation |
| `xxl` | 48pt | Large visual spacing |
| `hero` | 64pt | Hero/onboarding margins |

### Layout

| Token | Value | Usage |
|-------|-------|-------|
| `sidebarMinWidth` | 200pt | NavigationSplitView sidebar |
| `contentMinWidth` | 500pt | Content pane minimum |
| `windowMinHeight` | 560pt | Main window minimum height |
| `cornerRadius` | 16pt | Standard rounded surfaces |
| `cardCornerRadius` | 14pt | Cards, detail surfaces |
| `rowCornerRadius` | 12pt | List row hover backgrounds |
| `dropZoneCornerRadius` | 20pt | File drop zone |
| `buttonCornerRadius` | 12pt | Custom-drawn buttons |
| `minTouchTarget` | 44pt | HIG-compliant touch target |
| `dropZoneHeight` | 200pt | File drop zone target height |
| `playbackBarHeight` | 6pt | Audio playback progress bar |
| `audioScrubberHeight` | 44pt | Audio scrubber row |
| `videoPlayerMinWidth` | 320pt | Video player split min |
| `videoPlayerIdealRatio` | 0.4 | Video pane share of split |
| `thumbnailCardMinWidth` | 200pt | Library thumbnail card |
| `thumbnailAspectRatio` | 16:9 | Thumbnail card aspect |

### Shadows

| Token | Color · radius · y | Usage |
|-------|-------|-------|
| `cardRest` | black 6% · 4 · 2 | Cards at rest |
| `cardHover` | black 10% · 12 · 6 | Cards on hover |
| `portalLift` | black 12% · 16 · 8 | Floating panels, popovers |
| `meetingPill` | black 28% · 12 · 6 | Meeting recording pill |

### Animation

| Token | Duration | Curve | Usage |
|-------|----------|-------|-------|
| `selectionChange` | 0.15s | `.easeInOut` | List row selection, accent bar |
| `hoverTransition` | 0.12s | `.easeInOut` | Row hover, button hover effects |
| `contentSwap` | 0.2s | `.easeInOut` | Tab transitions, detail pane changes |
| `portalLift` | spring (0.3 / 0.7) | spring | Floating panel entry |
| `meetingPillHover` | 0.15s | `.easeOut` | Meeting pill hover |

**Overlay-specific animations** (in DictationOverlayView / IdlePillView):

| Animation | Duration | Curve | Usage |
|-----------|----------|-------|-------|
| Pill appear | 0.2s | `.easeOut` | Overlay show |
| Pill dismiss | 0.15s | `.easeIn` | Overlay hide |
| State cross-fade | 0.3s | `.easeInOut` | Pill state changes (opacity transition) |
| Waveform | 0.05s | `.linear` | Audio bars (tied to amplitude) |
| Success appear | 0.5s | `.spring(response: 0.4, dampingFraction: 0.7)` | Scale 0.8→1.0 + opacity |
| Button hover | 0.15s | `.easeInOut` | Cancel brighten / stop red glow |

### Sacred Geometry Components

Shared components in `Views/Components/SacredGeometry.swift`:

| Component | Description | Usage |
|-----------|-------------|-------|
| `TriangleShape` | Equilateral triangle inscribed in circle | Building block for merkaba |
| `SpinnerRingView` | Compact merkaba spinner (two counter-rotating triangles, glowing vertices, center nexus) | Dictation processing, transcription processing, settings footer |
| `MeditativeMerkabaView` | Larger, slower merkaba for empty states (softer opacity, primary-tinted) | Drop zone centerpiece, empty states |
| `SacredGeometryDivider` | Thin line with centered diamond ornament (Canvas) | Section dividers in detail views |

**SpinnerRingView parameters:**
- `size`: Default 26pt (overlay), 40pt (transcription), 16pt (settings), 10pt (row pills)
- `revolutionDuration`: Default 3.0s (overlay), 2.0–2.5s (processing), 8.0s (decorative)
- `tintColor`: Default `.white` (overlay), `.accentColor` (main window), `.secondary` (decorative)

**MeditativeMerkabaView parameters:**
- `size`: Default 64pt, typically 40–80pt in app (drop zone 80, empty states 40–72)
- `revolutionDuration`: Default 6.0s, 8.0s for background idle (DictationHistoryView), 12.0s for compact empty states (PromptLibraryView)
- `tintColor`: Default nil (uses `.primary`), `.accentColor` when drawing user attention
- `animate`: Default `true`. Respects `accessibilityReduceMotion` automatically

| Animation | Duration | Curve | Usage |
|-----------|----------|-------|-------|
| Merkaba rotation | configurable | `.linear` (repeating) | Two counter-rotating triangles — the only animated property |

Center and vertex glow are static (constants `centerGlow = 0.32`, `vertexGlow = 0.45`, set to the visual midpoint of the former pulse ranges). Removed in the idle CPU fix: pulsing those opacities alongside `.drawingGroup()` forced per-frame bitmap re-rasterization.

---

## Historical UI Roadmap

> Historical implementation snapshot. Current release status lives in
> `spec/README.md`, and current feature exposure is controlled by
> `Sources/MacParakeetCore/AppFeatures.swift`.

### v0.1 (MVP)

All UI listed above is v0.1 except where noted:
- Main window with sidebar
- Dictation history (flat list + bottom bar player)
- Dictation overlay (all 5 states)
- Menu bar with status
- File transcription (drop zone + progress + result)
- Settings: Modes / Engine / AI / System tab shell with search

### v0.2 (AI Refinement)

- Vocabulary sidebar item (global processing mode, pipeline guide, custom words & snippets management)
- Custom Words management view (sheet from Vocabulary)
- Text Snippets management view (sheet from Vocabulary)
- No per-dictation context-mode picker on the dictation overlay; processing mode stays a global Vocabulary default.

### v0.3 (Import & Export, Historical Target)

- Feedback sidebar item (form with category cards, community link)
- YouTube URL input field in transcription view
- YouTube download phase text + determinate percent bar in transcription processing UI
- Batch processing queue view
- Export format picker (TXT, SRT, VTT, DOCX, PDF, JSON)
- Export history on transcription detail

### v0.4 (Polish & Launch)

- Speaker labels in transcript display
- Speaker color coding
- Onboarding flow (permissions, first dictation)
- Empty states for all views

---

## Accessibility

- All interactive elements must have accessibility labels
- Keyboard navigation: Tab through all controls, Enter to activate
- VoiceOver: All states announced (recording, processing, success, error)
- Reduced Motion: Disable waveform animation, use static indicators
- High Contrast: Pill uses solid background, no transparency

---

## Platform Conventions

MacParakeet follows standard macOS patterns:

- **Window management:** Standard traffic lights, resizable, remembers position
- **Keyboard shortcuts:** Standard (Cmd+C copy, Cmd+Q quit, Cmd+, settings)
- **Context menus:** Right-click on dictation/transcription rows for actions
- **Drag and drop:** Native file drop with visual feedback
- **Menu bar:** NSStatusItem with NSMenu, standard submenu patterns
- **Settings:** In-app settings view (not a separate Preferences window), matching modern macOS apps

---

*Last updated: 2026-06-21*


## Ask investigation activity

Ask uses one quiet activity disclosure above each assistant answer. During a run,
its label follows host-owned source operations and planning, writing, and reference
validation phases. The existing Markdown renderer displays the streamed answer;
there is no artificial typing delay or percentage estimate. Text publication is
coalesced to 33 ms with a trailing flush during provider pauses; terminal content
comes from the saved service result.

Expanding activity shows bounded search queries, selected-source titles, returned
counts, continuation availability, and failed/cancelled steps. Empty searches are
completed operations, not failures. Counts describe returned results, never full
corpus coverage. The user's expanded state survives the transition to the saved
answer within the current view. Saved activity is collapsed by default on reopen.
Source citations remain the separate path to inspect supporting passages.

Scrolling follows content growth while the reader stays at the bottom. Moving up
suspends following; Jump to latest resumes it. Submitting a new question returns
to the latest turn. Disclosure motion and explicit jumps respect Reduce Motion;
streaming growth does not queue scrolling animations. Activity text and controls
use native type, dynamic system colors, and the shared button styles.

Activity is stored locally with the answer and exposed through the CLI contract.
It contains no copied transcript passages, raw provider errors, or model reasoning.
See [Ask contract](contracts/ask-workspace.md) for bounds and interruption semantics.
