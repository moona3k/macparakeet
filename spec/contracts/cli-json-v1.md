# CLI JSON v1

> Status: ACTIVE - public automation contract for `macparakeet-cli`.

## Published CLI 5.1.0 limitation (2026-10-31)

The intended corrected-transcript consumer rule in ADR-031 is not fully
implemented in the published CLI 5.1.0 binary by `history transcriptions`, `history search-transcriptions`, or
`history favorites`: their JSON serializes stored rows without the effective
correction projection. Use history to discover IDs, then `export <id> --format
json --stdout` or `meetings show <id> --json` for corrected content. See the
[parity map](../../integrations/capabilities.md#1-published-cli-history-json-can-return-superseded-text-and-speakers)
for scope. This annotation records a defect; it does not redefine the intended
contract. The source fix merged in
[PR #1304](https://github.com/moona3k/macparakeet/pull/1304) as `264c11c33`
and is the behavior the history bullet below describes; the CLI changelog lists
it in prepared version 5.2.0. The published 5.1.0 binary keeps this limitation until a
CLI release containing the fix is installed.

## Purpose

`macparakeet-cli` is the stable automation surface for local scripts, coding
agents, and external tools. JSON modes must remain machine-readable on stdout,
with human progress/status kept off stdout.

`voice-control replay` is the sole experimental output-shape exception. It
routes a saved Voice Control observation for diagnosis and never observes or
acts on the live screen. Its report fields may change while Voice Control is
release-gated; the shared stdout, stderr, and failure-envelope rules below
still apply.

## Producers

- `CLIHelpers.printJSON`
- `CLIHelpers.printEnvelope`
- `CLIHelpers.emitJSONOrRethrow`
- Commands that expose JSON-on-stdout modes through `--json`, `--format json`,
  or `--envelope`
- `SpecCommand`

## Consumers

- Local shell scripts and `jq` pipelines.
- Coding-agent integrations.
- Smoke and support workflows.
- `integrations/README.md` users calling `macparakeet-cli` from outside this
  repo.

## Stable Conventions

- JSON payloads are written to stdout for the command's documented JSON stdout
  mode.
- Export-style commands can also write JSON files. For those commands,
  `--format json` alone may write a file and print the path; use the command's
  documented stdout mode from `macparakeet-cli spec --json` when a caller needs
  parseable JSON on stdout. For `meetings export`, that mode is
  `--stdout --format json`.
- Human progress/status is written to stderr.
- JSON uses ISO-8601 dates, sorted keys, and pretty printing through the shared
  encoder.
- `macparakeet-cli spec --json` is the installed binary's machine-readable
  command catalog, with `cliVersion`, per-command `readOnly`/`jsonMode`,
  arguments, options, output summaries, and supported config keys. It is not
  a JSON Schema for each payload or a side-effect sandbox. Family-level
  `readOnly: false` can include a non-repairing default invocation (`health`);
  read commands may still initialize directories or migrate an older supported
  schema when opening the database.
- `search --json` returns an array of segment hits with `transcriptionId`,
  `title`, ISO-8601 `recordedAt`, `source`, `seq`, nullable `startMs` and
  `speaker`, `snippet`, and nullable `rank`. CJK substring-fallback hits use
  `rank: null`. Local-file `title` values use an explicit title override when
  present, otherwise the original media filename; transcript-derived opening
  words do not replace the source filename.
- For `search --since/--until`, a bare `yyyy-MM-dd` is interpreted in the
  user's local calendar and time zone: `--since` starts at local midnight and
  `--until` includes the full local day. Full ISO-8601 timestamps with `Z` or
  an explicit offset retain that stated zone.
- `calendar upcoming --json` returns a flat array of event objects. Existing
  `CalendarEvent` fields are unchanged. Additive fields are `skipped`
  (boolean) and `skipScope` (`"occurrence"`, `"event"`, or `null`). Recurrence
  is not exposed. Membership, `--filter`, and declined-fetch behavior stay as
  before this feature.
- `history transcriptions --json`, `history search-transcriptions --json`,
  and `history favorites --json` return arrays of saved transcription objects
  with active corrections resolved through the shared effective projection.
  `cleanTranscript`, `speakers`, `speakerCount`, word `speakerId` values,
  `diarizationSegments`, and `transcriptSegments` reflect the same corrections
  as the app and JSON export. An intentionally omitted transcript has empty
  `cleanTranscript` and no effective segments; consumers must not treat that
  empty string as missing and restore raw text. `rawTranscript` and recognized
  word strings/timestamps remain automatic evidence, not a second edited
  transcript. Fields, array shape, metadata, ordering, filters, and limits are
  unchanged. These reads never persist the materialized projection back over
  the automatic transcription row.
- `transcript --json` returns one object with transcription metadata and an
  ordered `segments` array. Segment objects contain `seq`, nullable timing and
  speaker fields, `text`, and `segmenterVersion`. Its Local-file `title` follows
  the same override-then-original-filename rule as search results.
- `transcribe --format json` may include nullable `audioTrackOrdinal` on its
  `Transcription` object. It is zero-based and non-null only when a local-file
  audio stream was selected explicitly; this additive field does not change
  stdout/stderr or envelope shapes.
- `retranscribe --update` returns the completed row already committed by the
  shared transcription service for saved transcriptions and meetings. Concurrent
  notes/chat edits or clears, renames, favorites and audio metadata changes
  merged by that service remain authoritative. The CLI performs no second save
  after completion, including when the row is deleted before output is emitted.
  A recording deleted before the completion transaction cannot be recreated.
  Dictation reruns require the row still to exist with its original status;
  for non-empty results, deletion or a status change yields the existing
  `lookup` error with exit `1`. A blank failed-dictation retry is rejected as
  `emptyTranscript` before the completion status guard.
  That status check is not a general revision check for same-status dictation
  edits. These rules do not change JSON fields or exit-code meanings.
- Transcription-shaped JSON payloads include nullable `splitProvenance`. It is
  non-null only for a saved child created by Split and transcribe, with
  `operationId`, `sourceId`, the snapshotted `sourceTitle`, approved
  `approvedStartMs`/`approvedEndMs`, zero-based `ordinal`, and ISO-8601
  `splitCreatedAt`. The provenance is historical and remains valid when the
  source row, operation receipt, or a sibling is later deleted.
- `cards list --json` returns an array; `--ndjson` returns the same card objects
  one compact object per line. Each object has exactly `transcriptionId`,
  `title`, `date`, nullable `durationMs`, `source`, nullable `attendees`, the
  six provenance fields (`cardSchemaVersion`, `transcriptHash`,
  `segmenterVersion`, `promptVersion`, `model`, `generatedAt`), `synopsis`,
  `topics`, `decisions`, and `actions`. Nullable citation/owner/attendee fields
  are explicit `null`. File/URL decision and action arrays are empty. Cards
  whose transcript hash, segmenter version, prompt version, or card schema
  version is stale are suppressed; list output contains current cards only.
  Local-file card titles follow the same override-then-original-filename rule.
  Listing may refresh outdated derived transcript segments before checking
  card freshness; it does not generate cards or call an LLM. The catalog's
  read classification is not a guarantee of zero database writes.
- `cards generate --json` returns selection and progress counts, nullable
  prompt/completion/total token totals, explicit `estimatedCostUSD: null`, and
  per-recording failures. Human progress remains on stderr. Any failed item
  makes the command exit `1` after emitting the aggregate report.
  For `--stale`, `selected` is the prefiltered missing/stale subset, not every
  completed transcription. Successful backfills also rebuild `cards_fts`.
  Token sums use checked arithmetic. A missing receipt total contributes the
  checked sum of its two component counts when both exist; an explicit provider
  total takes precedence. Overflow makes that aggregate `null` for the rest of
  the batch rather than reporting a partial total from later receipts.
- `--envelope` success output uses `{ ok, command, data, meta }` and does not
  change an existing command's plain `--json` success shape.
- Commands that expose both `--json` and `--envelope` reject the combination.
- JSON object keys are camelCase. The one exception is the `transforms` family
  (`is_built_in`, `created_at`), which predates this convention; its keys are
  frozen for v1 and would only change at a major boundary. New commands use
  camelCase.
- `prompts add/list/show/set --json` prompt objects include additive optional
  `inferenceSettings`. When
  present it is an object with optional `temperature`, `topP`, `topK`, and
  `maxTokens`, plus `thinkingMode` (`providerDefault`, `enabled`,
  or `disabled`) and optional `reasoningEffort` (`low`, `medium`, `high`, or
  `xhigh`). Reasoning effort is normalized away unless thinking is enabled.
  This value records the prompt's request; it does not prove
  that every field is supported by the provider selected for a later run.
- The same prompt JSON objects include additive Boolean
  `includeMeetingNotes`, the result prompt's automatic meeting-notes context
  preference. Its generic default is `false`; newly seeded built-in Summary
  prompts set it to `true`. Existing saved settings and historical result
  snapshots are preserved. `prompts restore-defaults` preserves this preference.
  The `--include-meeting-notes` flag on
  `prompts set <prompt>` enables it and `--no-include-meeting-notes` disables
  it; the flags are mutually exclusive and rejected for Transform prompts.
  Explicit `{{userNotes}}` custom-template substitution remains
  independent of this preference.
- Version-aware prompt JSON adds `activeVersionId`, `activeVersionNumber`, optional `modelOverride`,
  optional canonical provenance, and optional
  deletion metadata without removing existing prompt fields. `prompts history
  --json` returns an array of immutable version objects with `id`, `promptId`,
  `versionNumber`, `content`, optional `inferenceSettings`, optional
  `modelOverride`, `origin`, optional `changeNote`, and `createdAt`. `prompts
  show --version N --json` returns the selected version rather than silently
  substituting the active version. `prompts diff --json` returns prompt/from/to
  identity, deterministic Markdown source hunks, and structured changed
  settings/model values. Restore and soft-delete mutators return the resolved
  affected prompt object; restore creates a new version and never rewrites an
  old one. The new version's `createdAt` and the prompt's `updatedAt` record
  the restoration time.
- `prompts collections list|reorder --json` returns arrays of collection
  objects; `add|rename --json` returns one collection object. Collection objects
  have `id`, `name`, optional `colorToken`, `sortOrder`, `createdAt`, and
  `updatedAt`. Collection UUIDs are full UUIDs on mutation commands.
  `reorder` accepts the complete, unique ordered UUID list and rejects a stale
  or incomplete list without changing the saved order. `delete --json` returns
  `{ "deleted": true, "id", "name" }`; it makes affected prompts unfiled and
  never deletes a prompt or its version history. `prompts add --collection ID`
  and `prompts set --collection ID|--no-collection` set organization metadata.
  Collection-only updates do not create prompt versions; a combined versioned
  settings update commits membership alongside one new settings version
  atomically. `--collection` and `--no-collection` are rejected with a
  source-scoped auto-run update; make those two updates separately.
- `prompts set --label LABEL --available|--unavailable` updates one active
  label rule. `--all-labels` updates only the fallback for transcriptions with
  no matching explicit label rule, across all sources; it preserves label
  exceptions. Adding the first label rule preserves the previous implicit
  available fallback; use `--all-labels --unavailable` to restrict unmatched
  transcriptions. `--json` returns the saved label policy (`id`, `promptId`,
  `scopeKind`, optional `labelId`, `isAvailable`, `createdAt`, `updatedAt`).
  Availability is independent of auto-run: configure automatic execution
  separately with `--source SOURCE --auto-run|--no-auto-run`. The obsolete
  fork flags `--meeting-type` and `--all-meeting-types` fail with replacement
  guidance because their former type-scoped semantics cannot be represented
  faithfully by label availability. They never write inactive legacy policies.
- `prompts run` checks label availability before provider execution for every
  transcription source, using the same rules as the app. With no policies, availability defaults to everywhere. Matching explicit
  label rules take precedence and any available match wins; otherwise the
  all-label fallback applies, or availability is denied. Legacy meeting-type policies do not control runtime availability.
  Hidden and non-result prompts remain unavailable. Source-scoped auto-run
  settings do not prevent a manually requested run of an available prompt.
- A prompt model override is passed to the selected provider, which validates
  its model identifiers and aliases during generation. Model discovery results
  are not an exhaustive allow-list. For the Local CLI provider, an override
  differing from the configured model is rejected before command execution:
  changing a model string cannot reconfigure its command template. Apple
  Intelligence likewise rejects a model override before generation; it always
  uses the on-device system model.
- LLM result JSON envelopes include additive optional `effectiveSettings` with
  the same object shape. For `prompts run --json`, a present value is the
  normalized adapter receipt after provider/model filtering. Absence means no
  effective receipt is available; callers must not reinterpret it as raw
  upstream-provider defaults. `llm summarize --json` uses the same generation
  path and may report its resolved baseline settings without loading a saved
  prompt. For Gemini 3 models, inherited prompt-generation sampling omits
  temperature so the provider chooses its default; an explicit saved temperature
  remains an override. This applies to `prompts run` and the shared `llm summarize`
  path. Historical receipts are not rewritten. Chat and Transform commands omit this receipt.
  `prompts set` can create or clear versioned model and inference overrides with
  `--model|--active-model`, sampling, thinking, and
  `--provider-default-settings` flags. Results do not include requested-settings
  snapshots or unsupported-field metadata. Transform execution also applies saved version settings, but its command
  output does not expose the prompt-result effective-settings receipt. Invalid numeric settings fail before persistence or generation.
  Optional usage totals are derived from two reported component counts only
  when the sum is representable; otherwise the total remains unknown while
  reported components are preserved.
- `meetings results list|add|edit --json` prompt-result objects include additive
  optional `inferenceSettingsSnapshot` with the same settings shape. When
  present it is the effective receipt stored with the result; imported results
  created by `meetings results add` omit it.
- Saved prompt-result JSON objects include additive Boolean
  `includeMeetingNotesSnapshot`, the automatic-context preference captured for
  that generation. `false` covers migrated and externally imported results.
  Nullable `userNotesSnapshot` contains the exact normalized, bounded notes
  value supplied to prompt assembly, not necessarily the full canonical note.
  Results saved by older versions can hold uncapped notes.
  Provider context limits can further trim the assembled prompt before dispatch;
  this snapshot records assembly input, not byte-exact network payloads.
- `meetings results list|add|edit --json` prompt-result objects may include
  `sourceTranscriptHash`, a
  SHA-256 receipt of cue words when timed cues are available on an unedited
  transcript, otherwise trimmed automatic clean/raw text. The field is
  omitted when the source is unknown; existing rows retain that unknown
  source on migration because the transcript may already have changed.
- Saved prompt-result JSON objects include additive nullable
  `outputLanguagePolicySnapshot` (`follow-transcript` or a language code).
  Omission means no meeting AI language policy was recorded, including earlier
  and externally imported results; regeneration then uses the current setting.
- Prompt-result objects may additionally include nullable `promptId`,
  `promptVersionId`, `providerSnapshot`, and `modelSnapshot`. Library-driven
  CLI/app generation populates those execution receipts. Historical and
  externally imported results may omit them; omission never means the current
  prompt/provider/model should be inferred.
- Saved prompt-result JSON objects include additive nullable `contentEditedAt`.
  When present it is the timestamp of the last in-place user edit of `content`.
  Omission means no in-place edit is recorded. Generated, historical, and
  externally imported results can all omit it; absence does not establish who
  wrote the content.
- `meetings results edit <meeting> <result-uuid>` changes the existing result's
  content without changing its ID or generation provenance. Supply exactly one
  `--content`, `--file` or `--stdin` input and exactly one `--expected-content`
  or `--expected-content-file` precondition. The precondition is compared
  exactly, including whitespace, in the conditional database write. Blank new
  content is rejected. A stale content precondition returns `conflict`, exit
  `1`, without overwriting the result. Success returns a
  `MeetingPromptResultRecord` and sets `contentEditedAt`. Artifact refresh is
  best-effort: a failure warns on stderr without rolling back the saved database
  edit. The
  command never deletes audio. Missing/wrong-meeting result IDs fail
  instead of editing another recording's result.
  The GUI follows the same exact-content precondition, captured when its editor
  opens. Reloading that recording cannot replace the editor's original baseline
  with a newer CLI edit; a conflicting save keeps the draft without overwriting
  the current result.
- Task overrides may exist without a default provider. In that state the
  default and unconfigured inherited tasks report `configured:false`, while an
  explicit cleanup or analysis route reports `configured:true` and
  `inherited:false`. `llm routes reset` returns an unconfigured route if there
  is no default. Apple Intelligence is accepted for `cleanup` only by
  `llm routes set`; analysis selection fails validation before persistence.
- `llm routes list --json` returns `{ok:true,routes:[...]}`. Each entry has
  `task` (`default`, `cleanup`, `analysis`, `transform`), `inherited` and
  `configured`; configured entries also include `provider`, `model`, `isLocal`
  and a redacted `endpoint` origin. Credentials, URL userinfo, path, query and
  fragment are never emitted. `llm routes set|reset <cleanup|analysis> --json`
  returns `{ok:true,route:{...}}` with the same entry shape. Listing and route
  descriptions do not read Keychain. Set accepts the
  inline provider options but saves a task override instead of making an LLM
  request; when `--model` is omitted it uses the provider's current GUI default.
  Apple Intelligence can serve only `cleanup`; setting an `analysis` override
  with `--provider appleIntelligence` fails validation before credentials or
  route metadata are changed.
  Explicit inline Apple Intelligence requests for summaries, chat, Ask, and Transforms
  also fail before dispatch through the shared service, including streams. They
  use the existing runtime-error envelope and exit code 1.
  Explicit models and custom-provider model requirements remain unchanged;
  one-off inline commands keep their historical compatibility defaults.
  Reset removes only that override. Explicit credential flags win,
  then saved provider credentials, then provider environment variables. Keys
  remain shared per provider, so an explicitly supplied replacement key applies
  to every route using that provider. Local CLI reuses the configured shared
  template and rejects a different `--command`. A running GUI may cache
  configuration until refreshed or relaunched. `configured` describes saved
  route configuration, not provider reachability. App availability is determined
  per task route; Default AI may be None when an explicit task route is configured. An already-open AI Settings draft can overwrite CLI
  changes when saved; close it before CLI mutations and reopen afterward.
  GUI model selection conditionally updates the route it displayed and refreshes
  instead of applying a stale choice to a concurrently changed route. Route
  metadata writers coordinate across app and CLI processes; this does not make
  credential changes and preference writes a single transaction.
  A busy rejection occurs before credential or route changes. A publication
  failure after mutation reports an unconfirmed save; read the current routes
  before deciding whether to retry, because the attempted change may have applied.
- `meetings show --json` and `meetings transcript --format json` expose
  `transcriptSegments` when the meeting row has durable segments. Each segment
  contains `id`, `startMs`, `endMs`, `speakerId`, `speakerLabel`, `text`, and
  `wordRange.startIndex` / `wordRange.endIndexExclusive` into the same payload's
  `wordTimestamps` array. Effective corrected segments may additionally contain
  `isTextEdited: true`; omission means no text/boundary correction is claimed
  for that segment. A one-to-one text correction retains the durable segment
  `id`. A structurally split or merged effective segment receives a deterministic
  effective `id` and includes `anchorTranscriptSegmentIDs` containing the
  durable source IDs. Callers that need stable citations should prefer these
  segments over re-segmenting words.
- Since CLI 4.0.0, `export --stdout --format txt` uses the same formatted output as TXT file
  export, with default metadata, timestamps, and speaker labels. JSON transcript
  text fields remain available for callers needing bare stored text. TXT/Markdown
  exports keep unassigned paragraphs separate; if named speakers exist, those
  paragraphs may be headed `Unassigned`. CLI 3.x returned bare stored text on
  this path; callers needing that content can select `cleanTranscript` with a
  `rawTranscript` fallback from JSON. This does not change JSON schema version 1.
- `prompts run` sends rich timestamped speaker context when honest automatic or
  segment timing exists. A corrected line uses its complete segment envelope;
  legacy whole-text edits and untimed recordings use the stored-text fallback.
- `export --format json`, `meetings show --json`, `meetings transcript
  --format json`, and `meetings export --stdout --format json` expose the
  effective speaker attribution. They include additive
  `speakerCorrectionsApplied` and `speakerCorrectionRevision` fields; revision
  `0` with `false` means the automatic baseline is active. The legacy
  `speakerCorrectionsApplied` name reports any active entry in the shared
  speaker/transcript correction journal, including text-only corrections; it
  does not assert that a speaker identity changed. Use `textCorrectionsApplied`
  for the independent timed-text/boundary signal.
- `meetings show --json` and `meetings transcript --format json` additionally
  include `textCorrectionsApplied` and `transcriptTextAlignment`. Alignment is
  `automatic`, `segment`, or `untimed`; `automatic` requires present automatic
  word timestamps, `segment` means rewritten text is timed only to segment
  envelopes, and `untimed` covers rows without word timestamps plus legacy
  whole-text edits. The same payload's `wordTimestamps` retain the
  automatic recognized text and timing as immutable evidence, so consumers
  must not substitute them for corrected-word timing.
- `meetings corrections edit-line|revise-text|merge-lines|rename|assign|merge-speakers|undo|redo|reset`
  mutates the
  same reversible correction journal as the app. Every command requires
  `--expected-revision` from the last transcript read; edit/merge/assign
  target current
  segment UUIDs from `meetings transcript --format json`. Speaker rename and
  merge-speakers use speaker ids from that same JSON. A stale revision or
  segment is rejected without advancing history. An identical speaker rename
  (trimmed label already on that speaker) succeeds without inserting a journal
  row or advancing revision. JSON success output is the
  updated `MeetingTranscriptRecord`, including the new revision and effective
  projection. JSON failures use `conflict` for a stale expected revision,
  `validation` for stale/unsupported segment targets and correction commands,
  and `input_empty` for blank replacement text. Conflict exits `1`; validation
  and empty-input misuse exit `2`.
- `meetings corrections revise-text` takes `--file PATH` or `--stdin` JSON:
  an array of `{"segment":"UUID","text":"replacement"}` or
  `{"segment":"UUID","omit":true}` entries. It requires
  `--expected-revision` and targets current effective segment IDs. Empty
  batches, duplicate IDs, unknown fields, blank replacements and ambiguous
  text/omit entries are rejected before a write. The batch is one atomic
  correction and one Undo step, matching the GUI reading editor. Omission
  removes a passage from the effective transcript, exports and AI context;
  automatic text, timings and audio remain intact.
- `history favorite|unfavorite --json` returns `ok`, `id`, and `isFavorite`.
- `history rename --title --json` returns `ok`, `kind` (`meeting` or `file`),
  `id`, and `title` (the effective display title). An identical title still
  succeeds without writing. YouTube and podcast rows are rejected before JSON
  success.
- `vocab words add --json` returns `ok` plus the stored `word` object,
  including `id`. `vocab snippets add --json` returns `ok` plus the stored
  `snippet` object, including `id`.
- `meetings show --json` meeting objects can include optional `startContext`
  for meeting rows. When present it contains `triggerKind`, `sourceMode`, and
  optional `frontmostApplication` (`bundleIdentifier`, `localizedName`).
  `triggerKind` may be `manual`, `hotkey`, `calendar_auto_start`, or
  `activity_detection` (the user accepted a detected-call recording prompt).
- Meeting list/show/export/transcript JSON can include additive optional
  `meetingType` and `meetingLabels`. A meeting type object has `id`, `name`,
  optional `colorToken`, optional `iconName`, `sortOrder`, and `isArchived`;
  a label object omits `iconName` and otherwise uses the same organization
  fields. An absent/null type means unclassified; an empty labels array means
  no labels. `meetings types list --json` and `meetings labels list --json`
  return arrays of those objects. Classification mutation JSON returns the
  meeting id plus its resolved optional type and complete label array.
- `meetings labels set <label> [--name <name>] [--color <token> |
  --automatic-color] --json` returns the stored `MeetingLabel` object and
  requires at least one change. The explicit canonical color tokens are
  `coral`, `green`, `amber`, `red`, `purple`, and `blue`; `orange` and `yellow`
  input is normalized to `coral` and `amber`. `--automatic-color` clears
  `colorToken` and omits it from the returned object. It
  cannot be combined with `--color`.
- `meetings list --type` and `--label` resolve a full UUID, an unambiguous UUID
  prefix, or an exact case-insensitive name before applying the filter in SQL.
  Multiple repeated filters use ANY semantics. `--unclassified` cannot be
  combined with `--type`. Archived types/labels remain resolvable for meetings
  that already use them but are excluded from default vocabulary lists.

- `meetings import <path> --json` returns one camelCase `MeetingImportRecord`:
  `id`, `completion` (`completed`, `partial`, or `needsRetry`), persisted
  `status`, `title`, historical `startedAt`, nullable `durationMs`, nullable
  `managedAudioPath`, and `warnings`. Warning objects contain stable `kind`
  and plain-language `message`, plus nullable `promptId` and `promptName` for
  a failed enabled prompt. Progress is stderr-only. Complete and partial
  records exit 0. A `needsRetry` record is printed first, then the command
  exits 1 without a failure envelope; if SIGINT caused the stopped result, the
  same record is printed before exit 130. Callers must open that saved meeting
  and retry transcription instead of importing the source again. Date-only
  `--started-at` is local midnight; ISO-8601 timestamps preserve their instant.
- `meetings show --json` and `meetings export --stdout --format json` may
  include `calendarEventSnapshot` for meeting recordings started from, or
  probably overlapping, a calendar event. The field is additive and local-only;
  attendee and organizer names/emails are user data and must not be mirrored
  into telemetry.
- `meetings show --json` and `meetings export --stdout --format json` include
  additive artifact path fields for meeting rows when the session folder can be
  resolved: `artifactMarkdownPath` points to `meeting.md`, and optional
  `rawMicrophoneAudioPath`, `cleanedMicrophoneAudioPath`,
  and `rawSystemAudioPath` point to retained meeting audio artifacts.
  `playbackAudioPath` is the canonical expected playback path and may precede
  preparation; its presence does not prove the file is available.
- `meetings artifact --json` and `--envelope` return additive
  `MeetingArtifactSnapshot` fields `markdownPath`, optional
  `rawMicrophoneAudioPath`, optional `cleanedMicrophoneAudioPath`, optional
  `rawSystemAudioPath`, optional `playbackAudioPath`, and optional
  `meetingCaptureReport`. An absent report, including on legacy recordings,
  means capture quality is unknown rather than healthy. The same refresh also
  writes `meeting.md`.
  Materialization is a write to generated views, not read-only inspection.
- `meetings export --format md --stdout` emits the same Markdown shape as the
  materialized `meeting.md`; use `--stdout --format json` when the caller needs
  parseable JSON on stdout.
- Recognition-time custom vocabulary boosting does not add JSON fields in v1.
  For Parakeet TDT `v3` and `v2`, enabled `vocab words` entries with no
  replacement text may improve the returned transcript text before downstream
  processing **when recognition boosting is enabled**. Its shared preference
  defaults to off; adding vocabulary alone does not enable it. Unsupported
  engines and empty vocabularies keep the unboosted path; human
  `vocab words list` support text is not a JSON contract.
- Destructive local mutators that advertise `--json` return a single success
  object with `ok: true` plus affected IDs, counts, or model/cache names. Use
  `macparakeet-cli spec --json` for each command's documented JSON mode and
  output summary.
- Prompt collection, prompt, and meeting-classification command names and option shapes are
  additive v1 surface: `prompts history`, version-aware `prompts show`,
  `prompts diff`, `prompts restore`, `prompts delete`, `prompts
  restore-deleted`, `prompts collections`, `meetings types`, `meetings labels`,
  `meetings classify`, and meeting list classification filters. Classification
  names and prompt content are local user data and never become telemetry dimensions.

## Split operation payloads

`meetings split preview --json` (and `create --dry-run --json`) returns
`sourceId`, `sourceTitle`, `totalDurationMs`, ordered `ranges` with `startMs`
and `endMs`, track-presence Booleans, and an opaque `sourceIdentity` string.
Pass that string unchanged to `create --expected-identity`. Preview, dry-run
and status use a read-only database connection without migrations.

`create`, `resume`, `discard`, and `status` return a `MeetingSplitOperation`;
`status --source` returns an array. Its `id`, `idempotencyKey`, `sourceId`,
frozen `request`, ordered `childIds`, `status`, timestamps and `childProgress`
describe durable creation and processing separately. Progress entries carry
`childId`, `stage`, `outcome`, optional `errorMessage`, and `updatedAt`.
Operation `committed` means all recordings were saved, not that transcription
succeeded. Any failed child causes exit 1 after emitting the complete receipt,
without a second failure envelope. Deleted children may remain in the
historical receipt and are never recreated.

See [Split and transcribe](meeting-splitting.md) for stage values, ownership,
retry and original-preservation semantics. These are additive v1 commands;
progress stays on stderr. The default creation key uses canonical sorted JSON
so identical source/cuts/titles remain idempotent across CLI processes.

## Failure Envelope

After argument parsing succeeds, JSON-aware command failures emit this shape on
stdout:

- `ok`: always `false`
- `error`: human-readable message
- `errorType`: stable low-cardinality string
- `fix`: optional actionable hint
- `meta`: optional object with `schemaVersion`, `generatedAt`, and `warnings`

The process exit code remains the source of truth for branching. The envelope
explains why the command failed.

For `vocab import`, malformed or unsupported bundles use `import_schema` and
exit `2`; an empty `replace-all` bundle uses `input_empty` and exit `2`.
A stale import preview uses `conflict` and exit `1`; file I/O failures remain
runtime errors.

## Exit Codes

- `0`: success
- `1`: runtime failure after work was attempted
- `2`: validation or invocation misuse
- `130`: interrupted by SIGINT

Parse-time and `validate()` failures happen before command `run()` and may
surface through ArgumentParser's plain-text stderr path. Downstream automation
must check the exit code first and not require a JSON envelope for parse-time
misuse.

`health --json` is a component report, not a single readiness verdict or a
failure envelope for each missing dependency. Inspect its statuses and paths.
Its database probe does not create/migrate the database; `schema_skew` calls
for upgrading the CLI, never resetting user data. Without repair flags it
does not download models/helpers or create application directories.

For the boundaries of `--database`, DEBUG state-root overrides, shared
preferences, and artifact mutations, use the
[integration isolation rules](../../integrations/README.md#safe-automation-and-isolation).

## Non-Stable Fields

- `meta.generatedAt` changes on every envelope.
- Human-readable `error` and `fix` copy can improve when `errorType` and exit
  code semantics stay stable.
- The command catalog can add commands, options, fields, and new `errorType`
  values in minor releases.

## Versioning And Compatibility

The current CLI spec schema is `macparakeet.cli.spec` v1. Additive catalog
fields are v1-compatible. Removing a stable catalog entry such as a command,
option, or configuration key is a breaking CLI-surface change and requires a
new CLI major even when the catalog envelope stays schema v1. Removing or
renaming failure-envelope fields, changing exit-code meanings, or moving
JSON-mode status text to stdout is also breaking and requires explicit
version/changelog treatment.

## Tests that enforce this

- `SpecCommandTests`
- `LLMJSONOutputTests`
- `LLMRoutesCommandTests`
- `MeetingsCommandTests`
- `MeetingVADSimCommandTests`
- `TranscribeCommandTests`
- `ConfigCommandTests`
- `HistoryCommandTests`
- `ModelLifecycleCommandTests`
- `QuickPromptsCommandTests`
- `TransformsCommandTests`
- `SearchCommandTests`
- `CardsCommandTests`
- `VocabCommandTests`
- `CalendarUpcomingJSONTests`

Focused coverage pins spec conventions, failure-envelope fields, exit code
entries, JSON wrapper failure envelopes, JSON validation exit-code
normalization, agent-facing meeting commands including durable transcript
segments and additive artifact paths, command-level JSON failure envelopes, and
`--json`/`--envelope` mutual exclusion.

## Optional Orukeet model identity

`models list` may include the additive `parakeet-orukeet` entry. Its engine is `parakeet` and variant is `orukeet`; it does not change the default v3 selection. `models download/select/delete parakeet-orukeet`, `config set parakeet-model orukeet`, and `transcribe --parakeet-model orukeet` address the independent preview cache. Transcription results attribute this model as `engineVariant: "orukeet"`, never `v3`.

## Cohere model identity

`models list` includes `cohere-transcribe` (03-2026), `cohere-transcribe-2-nano` and `cohere-transcribe-2`. Each has engine `cohere` and variant `03-2026`, `2.0-nano` or `2.0`. `models select` of a Cohere id saves both the engine and the `cohere-model` setting; `models status --json` reports it as `cohereModelVariant`. `transcribe --cohere-model` and `retranscribe --cohere-model` override it for one run. Transcription JSON from a 2.0 checkpoint adds `wordTimestamps` (confidence `0`, no score reported) and an `engineVariant` of checkpoint plus compute policy, such as `2.0-nano-ane`; 03-2026 output keeps `ane` or `gpu` and no word timestamps.

## When this changes

Update this file, `Sources/CLI/CHANGELOG.md`, `docs/cli-testing.md`,
`integrations/README.md` if external callers are affected, and the focused CLI
tests in the same PR.

### Experimental Ask streaming progress

Developer-gated `ask send --stream` retains its existing `activity`, `text`,
and terminal `conversation` NDJSON records and adds `phase` and `step` records.
Phase records contain `phase` (`planning`, `writing`, `validating`). Step
records contain `step`, an `AskActivity`; upsert by its `id`. Completed
conversations expose optional `messages[].activities`, preserving compatibility
with older messages. Limits, count semantics, and fields are defined in
[the Ask workspace contract](ask-workspace.md). Consumers should ignore unknown
event types and optional fields.

### Meetings awaiting playback preparation

A processing meeting may have durable source audio before its canonical
playback file exists (#1291). Its `filePath` and `playbackAudioPath` remain the
intended canonical path for identity/recovery; optional `durationMs` is absent
while unknown. Consumers must not infer file availability from either path.
This also applies to `playbackAudioPath` in artifact snapshots and exports;
source artifact paths continue to report retained files under their existing rules. Completed meetings
retain measured playback durations and the existing schema. There are no new
CLI capture start/stop commands.
