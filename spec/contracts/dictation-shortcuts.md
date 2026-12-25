# Dictation shortcuts

## Purpose

Ordinary dictation has a primary and an optional additional pair of shortcuts,
each with push-to-talk and hands-free roles. All shortcuts are global across
connected keyboards. This solves #1197 (Fn on the Mac keyboard and another key
on an external keyboard, active together) without device profiles, new capture
sessions, or changes to audio, transcription, formatting, paste, or privacy
behavior.

The contract protects what the shortcuts promise to every other part of the app
and to scripted callers: where the additional shortcuts are stored, which
triggers collide, which gestures each pair provides, which shortcut owns a take,
and that one shortcut's use never silently ends another's take.

## Producers

- `SettingsViewModel` and `HotkeyTrigger` persist the two additional triggers in
  app UserDefaults and post the existing role notification when one changes.
- `AppHotkeyCoordinator.dictationHotkeyPlan` merges the primary pair, AI polish,
  and the additional pair into one accepted plan.
  `makeDictationHotkeyManager(spec:in:resumeMode:)` builds one `HotkeyManager`
  per accepted spec and configures it with every other accepted trigger as a peer.
- `HotkeyConflictPolicy` decides collisions for Settings, onboarding, and the
  coordinator's auxiliary shortcuts.
- Settings > Capture > Dictation keeps the primary rows. Its Additional
  shortcuts disclosure holds the two optional recorders, explains that both
  shortcuts stay active, and summarizes the configured gestures when collapsed.
  Each recorder keeps the standard validation warnings (a chosen standalone key
  is intercepted system-wide) and its Disable action.

## Consumers

- `HotkeyManager` and `HotkeyGestureController` turn physical events into
  start, stop, cancel, and discard outputs.
- The dictation flow starts, stops, cancels, and undoes takes from those outputs
  and reports recording-mode changes back through the coordinator.
- The menu bar hint, the Settings and onboarding conflict checks, the meeting
  and file/URL transcription shortcuts, and Transform shortcut registration
  read the additional triggers as reservations.
- `macparakeet-cli` Transform shortcut assignment (`appHotkeyCollision`) reads
  the two UserDefaults keys directly and rejects a collision with either
  additional trigger, with its existing error shape.

## Stable fields

### Storage and defaults

- The additional triggers are `HotkeyTrigger` JSON under the app UserDefaults
  keys `alternateHandsFreeHotkeyTrigger` and `alternatePushToTalkHotkeyTrigger`.
  Missing or invalid values resolve to disabled, and disabling one slot leaves
  the other unchanged. No default key is claimed.
- Primary defaults and legacy migrations are unchanged (shared Fn). The
  additional slots never migrate from or replace the primary pair.
- A change to either slot uses the existing role notification to refresh the
  shortcuts, menu hints, and Transform reservations.

### Collision semantics

- Within each pair, identical enabled triggers create one combined manager:
  hold to talk, double-tap for hands-free, tap to stop. Different triggers keep
  the existing single-tap hands-free and hold-only gestures. Sharing one trigger
  across both slots of the additional pair is allowed.
- Across pairs, duplicate or physically overlapping triggers are rejected.
  Additional shortcuts reserve their triggers against AI polish, meetings,
  file/URL transcription, and Transforms, and each of those reserves against
  them. The existing bare-modifier versus chord exception remains.
- Between the additional pair and the primary pair or AI polish, two chords on
  the same terminal key are rejected even with different modifiers. Both
  keyboards can send that key, so a held take could not tell a peer's key
  release from its owner's. Within one pair, and within the primary pair and AI
  polish, the long-standing rule is unchanged and such chords may coexist.
  Settings, onboarding, and the runtime plan apply this one rule.
- Runtime plans keep primary and AI-polish bindings ahead of conflicting
  additional bindings imported outside Settings. A rejected binding reports a
  conflict instead of installing a competing tap.
- Bare Fn is not an overlap with an Fn chord such as Fn+Space, so both may be
  accepted across pairs. Whenever any accepted shortcut is an Fn chord, every
  bare-Fn hold or double-tap shortcut waits out the tap threshold before it
  starts a held take, so the chord is not suppressed by an earlier Fn start.
- Transform CLI assignment respects both additional keys and keeps its existing
  collision error shape.

### Bare modifier presses

- Generic and side-specific Control, Option, Shift and Command reject modifiers
  arriving together, including remapped Hyper events. Latched Caps Lock is
  ignored. Releasing other modifiers cannot re-arm a rejected press.
- Push-to-talk also accepts a fresh trigger press if every other modifier
  (including Fn) has been down for at least 100 ms at that point. The age
  comes from observed events and does not add a timer. A side-specific
  trigger rejects the opposite side when the event identifies it. Generic
  flags alone cannot show whether the opposite side was already held.
  Passive Fn keeps its own rules.
- These pre-held modifiers may stay down or be released. Pressing one again,
  adding a side or pressing another key interrupts the gesture unless the
  held-take peer rules below apply. Recovery preserves ongoing exemptions
  without granting new ones to an active press.
- Recovery interrupts a modifier or modifier-only chord as soon as it
  detects interference. It cancels pending timers, silently discards a
  provisional take or cancels a confirmed hold. A later release does
  not repeat the action.
- Before starting or confirming a hold, the timers recheck Control, Option,
  Shift, Command and modifier-only chords. A side-specific single modifier
  requires its generic flag and its side bit. When both side bits are absent,
  the combined-session key state for the configured side can confirm it.
  Recovery uses the same evidence to track the next release, including
  when a replacement listener resumes a confirmed hold.
  A modifier-only chord must still match in full, with the held-take peer
  exemptions below. Passive Fn uses its own admission rules.
- A timer that sees a companion released revokes its exemption for the
  rest of that press, even if a peer holds the opposite side. A delayed
  release event remains harmless. A later press needs its own peer exemption.
- Timer checks run behind input already queued on the main thread, so a
  delivered release can use its event timestamp. If both release and
  re-press are entirely missed between observations, identical snapshots
  cannot distinguish them from one continuous hold.
- A clean recovery with an unmodified trigger still down keeps its original
  hold timer. Repeated recoveries do not extend the threshold. Typing after
  confirmation follows the normal cancellation and Undo rules.
- When one shortcut serves both hands-free and push-to-talk
  (`doubleTapAndHold`), a gap reported by the event tap during an unconfirmed
  press with pre-held modifiers cancels the pending start or silently discards
  provisional audio. Even a clean held snapshot cannot confirm or restart
  the old deadline. Before starting or confirming capture, the timers check
  that the tap is enabled and main has processed every interruption.
  Release and press again to start a new take.
- A single Control, Option, Shift or Command shortcut shared by both roles
  (`doubleTapAndHold`) can wait once for up to 100 ms when a timer sees
  the trigger up before its release event arrives. This requires continuous
  monitoring and no interference. At startup, only a bare press can wait,
  without starting capture. At the hold deadline, provisional audio can
  wait with or without pre-held modifiers. The owner's side can be up
  while the opposite side stays down for a configured peer. In that case
  wait for the owner's release even though the generic flag is still set.
  At the hold deadline the same wait applies when both side bits are
  absent and the combined session reports the configured key up.
- A modifier-only chord shared by both roles still has to match in full
  at startup. At the hold deadline, if a required component is up and
  no unclaimed modifier is down, allow the same single 100 ms wait for
  the first required release. The event must identify a component that
  is no longer down. A later snapshot cannot confirm the hold.
- For either wait, a timeout, a re-press, interference or a monitoring
  gap cancels the wait and discards any provisional audio.
- Delayed releases of inherited companions neither end nor extend the wait.
  A release event queued before a timer snapshot cannot restore a companion
  the timer saw released. A subsequent press still interrupts the take.
- The trigger release timestamp determines whether the original hold
  threshold was met, even if a timer already saw a later press. A short
  bare press can still count toward a double tap. A short modified press
  discards audio silently and cannot arm a double tap.
- A dedicated push-to-talk shortcut (`holdOnly`) keeps its pending start
  across a gap if the trigger remains down and recovery finds no interference.
  Capture starts as an active hold and skips the release window. Having
  other shortcuts configured as peers does not change the gesture mode.
- If recovery finds the trigger up, a modified hold can finish normally
  only if it was already confirmed and no recovery snapshot showed
  interference. Cancel an interrupted hold even if the extra modifier
  has since been released. Discard a still-provisional take silently,
  since the snapshot cannot establish when the trigger went up.
- A modified press never completes or arms a double tap and cannot start
  or stop hands-free recording. For a shared binding, releasing before
  the hold threshold discards any provisional take silently. Single-tap,
  double-tap-only and immediate global actions require an isolated press.
- A release that clears the generic modifier flag clears the remembered
  press even when the event names another key. The next bare press works
  immediately. While a gesture is active, additional generic modifier flags
  can interrupt it even without device-side bits, subject to the peer rules below.

### Ownership, Escape, and discard

- When replacing or suspending listeners, finish a pending push-to-talk
  stop immediately. Do not report the stop as cancelled or start another
  audio tail.
- For a held Control, Option, Shift, Command or modifier-only chord shortcut,
  process undelivered input from the retiring tap in order. Apply the same
  typing, extra modifier and peer rules as during live input. Stop at the
  first interruption that ends the take or the first release of the trigger,
  its configured side when applicable. A remapped release under another key
  cannot qualify a pending hold. If a timer already confirmed a hold,
  process that release as live input. An early timestamp can still disprove
  the hold, and a later press cannot inherit it.
  A gap invalidates a provisional hold that needs continuous monitoring.
  A later gap cannot invalidate an earlier release.
- When a qualifying release is still queued and the owner is replaced,
  the replacement starts the normal push-to-talk audio tail once. If no
  owner replaces it, finish the valid take immediately.
- The release timestamp still determines the duration if the timer saw a
  later press. A short press on a shared binding discards audio without
  arming a double tap on the replacement listener. Without a matching
  release, discard a provisional hold with pre-held modifiers.
- A replacement cannot confirm the old press from recording mode alone.
  For a confirmed take, only the matching owner can inherit its existing
  companion exemptions. The replacement checks those exemptions against
  its first keyboard snapshot. Publish all replacement listeners before
  reconciling resumed recordings so a cancellation reaches every listener
  and preserves the Undo countdown.
  If rebinding or installation failure leaves a held take without its
  owner, end the take before showing any alert. Failure to install a
  different shortcut does not end the owner's take.

- A hold-to-talk recording can only resume its owning shortcut after mode sync
  or listener refresh; another trigger's release must not stop it. Ordinary
  persistent recordings can stop through either ordinary hands-free shortcut.
  AI-polish recordings remain separate from ordinary dictation shortcuts.
- One manager dispatches Escape effects across all dictation taps, preserving the
  cancellation Undo window. Other managers clear a pending first press and its
  timers but leave live-take and cancel-window state unchanged on Escape, so
  they stay blocked until the flow resets them. Escape is never consumed, so it
  still reaches the front app whether or not it cancels.
- Discarding a provisional hold take (quick tap or interrupting key) releases
  the other taps that the start suppressed. Only a bare quick tap keeps
  its second-tap window.

### Owner-peer interference

Every dictation manager sees the same global event stream with combined modifier
flags, so another shortcut's keys reach the manager that owns a held take.

- A manager's peers are all other accepted triggers in the completed plan:
  the primary pair, the additional pair, and AI polish.
- While a manager owns a held push-to-talk take, including the provisional
  capture before the tap threshold, peer input does not interrupt it. Peer
  input is a configured peer modifier (a side-specific peer matches only its own
  side), the modifier prefix of a peer chord, the exact key of a peer key
  trigger, the terminal key of a peer chord while its modifiers are held, and
  the Fn key macOS reports when Fn is a peer. When an event carries no side
  bits, a side-specific peer is not ruled out, so the generic flag falls back to
  it. This exemption cannot establish that the owner's trigger is still down.
- A claimed peer key stays claimed until its keyUp, even if its chord modifiers
  release first. The claim ends with the take.
- When macOS disables and re-enables a tap during a held take, held peer
  modifiers and claimed peer keys are judged as in the live paths, so the
  owner's release still stops the take. Claims for keys no longer physically
  down are dropped. Outside a held take recovery stays conservative.
- Everything else still interrupts: ordinary typing, a chord's terminal key
  without its modifiers, another key under a chord prefix, an unconfigured
  modifier, and the opposite side of a side-specific peer.
- Suppressed peers never acquire ownership. Before a take starts, new
  input still interrupts the pending press. Releasing a pre-held modifier
  remains allowed. Owner release always executes and
  stops the take once.
- Matching follows the physical event the way the peer recognizes itself. It is
  not `HotkeyTrigger.overlaps`, which compares configurations. Interruption is
  never disabled as a whole, and passive Fn key bookkeeping and raw modifier
  flags are still recorded for peer input.

### Recording and onboarding

- Shortcut recording suspends all production taps. Resume re-reads settings.
- The optional slots participate in onboarding edit/reset conflict checks, but
  onboarding continues to teach and rehearse the primary pair only.

### Generated input and bare-Fn admission

- App-generated paste, copy/replacement, post-paste actions, and Unicode
  insertion carry the application marker and enter at the session posting
  point. Every hotkey listener ignores them before swallowing or processing
  gesture/release state. Third-party unmarked events still reach the existing
  gesture/interruption handling.
- Bare Fn reconciles held ordinary keys from HID state, so session-only stale
  output cannot block a fresh gesture, even after process or listener restart.
  Real pre-held keys/modifiers, physical typing, and contaminated-gesture
  cancellation retain their existing policy.
- Pre-held ordinary keys synthesized only at the session entry point do not
  veto fresh Fn, even when unmarked. Unmarked ordinary typing during a gesture
  retains its existing interruption behavior. This is not a promise to treat
  session-only remote/remapped input as a physical hold; those configurations
  need acceptance testing.
- An own synthetic key-up cannot override a genuinely held key. Unmarked
  observed releases retain the existing override for legacy/upstream HID
  contamination; tap recovery clears this evidence when events may be missed.
  This does not promise automatic repair of arbitrary stale HID state and does
  not post corrective releases or apply held-key timeouts.
- Custom-trigger synchronization, peer-claim recovery, and modifier-flag
  interpretation retain their existing combined-session/event semantics.
- Streaming interruption replays the intercepted event at the session entry
  point after attempting to flush the remaining text there. The copy preserves
  the original metadata and is not marked as application-generated output. It must not be
  promoted upstream into HID state.
- If that flush fails, user input resumes and this insertion must not post any
  remaining text afterward, including through retry or cancellation cleanup.
  For a non-cancelled insertion, report stopped insertion and offer clipboard
  recovery without automatic paste, even when no text was inserted. Task
  cancellation remains quiet: the caller suppresses success, recovery, and
  post-insert actions, and cancellation must not retry a stopped flush.

## Non-stable fields

- Settings layout and copy: the Additional shortcuts disclosure, its helper
  text, row order, and the collapsed summary.
- Menu bar hint wording.
- Diagnostic log text and the internal types that implement the policy.
- Exact debounce and tail milliseconds. The rule that a bare-Fn take outwaits the
  tap threshold when an Fn chord is accepted is stable.
- Existing Delete and typing-key warnings, which may be reworded.

## Versioning and compatibility

- The two UserDefaults key names and their `HotkeyTrigger` JSON are stable.
  Adding a slot is additive: a new key that defaults to disabled, reserved
  against every existing surface in both directions.
- Renaming or removing a key needs a migration that reads the old key and keeps
  decoding old values; do not drop persisted shortcuts silently.
- Collision semantics are stable. Loosening a rejection is additive. Rejecting a
  previously accepted combination for a persisted value needs a runtime conflict
  report, never a silent drop.
- The CLI reads the same keys and applies the same reservations as the app, so a
  key or collision change is also a CLI behavior change.

## Tests that enforce this

Focused suites: `HotkeyManagerTests`, `GlobalShortcutManagerTests`,
`AppHotkeyCoordinatorTests`, `HotkeyPeerInputPolicyTests`,
`HotkeyGestureControllerTests`, `HotkeyConflictPolicyTests`,
`SettingsViewModelTests`, `OnboardingShortcutEditorTests`,
`TransformsCommandTests`.

- `HotkeyManagerTests` covers the pre-held exception in
  `testPreheldModifierAllowsPushToTalkOnlyAfter100msAndCanBeReleased`,
  recovery in `testRecoveryCannotConfirmAProvisionalModifiedHoldFromAnIdenticalSnapshot` and
  `testModifiedHoldRecoveryDetectsSecondControlEvenIfReleasedFirst`, missed
  releases in `testMissedModifiedReleasePreservesInterruptionAcrossRecoveries`
  and `testMissedModifiedReleaseRequiresConfirmedHoldAndCleanSnapshot`, and
  Hyper release in `testSideSpecificLeftControlNotStuckAfterHyperReleaseOnOtherKey`.
- `GlobalShortcutManagerTests` covers immediate actions in
  `testBareModifierIgnoresChordUntilReleasedAndAcceptsNextPress` and
  `testStaleSideBitOnHyperReleaseDoesNotSwallowNextPress`.
- `HotkeyManagerTests` checks recovery before startup in
  `testRecoveryPreservesInheritedCompanionBeforeCaptureOnlyForHoldOnlyMode`
  and timer ordering in `testModifiedPressTimersCheckForMissedReleaseBeforeRecovery`.
  `testSideSpecificDeadlineWaitsForReleaseWhenOnlyGenericFlagsRemain`,
  `testModifierChordDeadlineWaitsForTheFirstRequiredRelease`,
  `testChordReleaseWindowRequiresCleanMatchingInputDuringRefresh`,
  `testSideSpecificTimersRejectStaleGenericControlAfterLeftControlRelease`,
  `testGenericOnlyModifierTimerRequiresIndependentEvidenceOfTheConfiguredSide`
  and `testModifierChordTimersRequireTheWholeChordAndRespectHeldPeers` cover
  the timer snapshots.
- `testRecoveryPreservesOriginalBareHoldTimerAndUndo` checks the original
  deadline. `testModifiedHoldDeadlineCannotBeatAQueuedTapInterruption` and
  `testModifiedHoldWaitsForTimestampedReleaseInFlightAtDeadline` exercise
  callback ordering. `BackgroundEventTapTests` verifies interruption counting.
- `testRefreshOrdersQueuedTapInterruptionsAndModifierReleases`,
  `testRefreshCannotTransferAPromotedHoldAfterRemappedRelease`,
  `testRefreshProcessesQueuedInputOnlyUntilTheOwnerRelease` and
  `testRefreshRequiresQueuedReleaseToIdentifyTheTrigger` cover which
  release can settle a take during refresh.
  `testReplacementStartsOneStopTailForQueuedRelease` and
  `testRefreshFinishesStopTailWithoutCancellingOrRestartingIt` distinguish
  a queued release from a stop that is already pending.
- `testDelayedCompanionReleaseKeepsOriginalReleaseWindow`,
  `testQueuedCompanionReleasesDoNotRestoreTimerRevokedExemptions`,
  `testBareTapReleasedBeforeStartupWaitsWithoutStartingCapture`,
  `testHoldDeadlineWaitsForOwnerReleaseWhileOppositePeerIsDown`,
  `testBareModifierHoldWaitsForReleaseInFlight` and
  `testDelayedShortModifierReleaseOverridesTimerConfirmationBeforeRepress`
  cover delayed releases. `testReplacementListenerTracksGenericOnlyFlagsWhenSessionConfirmsConfiguredSide`
  covers the session key fallback on listener replacement.
- `testModifiedHoldTimerRemembersCompanionReleaseEvenIfBothEventsWereMissed`
  and `testHoldTimerTracksInheritedShiftSeparatelyFromItsOppositePeer` check
  the lifetime of a companion exemption. The coordinator covers listener
  replacement in `testRemovingListenersDiscardsOnlyUnconfirmedModifiedHolds`,
  `testReplacementCancellationReachesAllListenersExactlyOnce`,
  `testRefreshUsesFirstQueuedModifierReleaseAfterTimerPromotion`,
  `testFailedReplacementStopsOnlyWhenTheHeldOwnerIsMissing`
  and `testReplacementListenerRestoresOnlyStillHeldCompanionsForConfirmedOwner`.

The coordinator tests deliver every physical event to all managers with combined
flags, in both delivery orders, for each owner trigger kind, and assert no
cancellation or discard, one start, and exactly one stop on owner release. They
also pin the interference negative controls above.

Native acceptance (not established by synthetic manager tests, which do not show
physical Bluetooth or Accessibility event delivery): keep Fn on the Mac
keyboard, assign Delete to both additional roles, exercise hold/release and
double-tap/stop on both keyboards, stop a hands-free take from the other
keyboard, and verify that pressing and releasing the other shortcut cannot end a
held take. Test disable/relaunch and conflict recording.

## When this contract changes

- Update this document and the matching focused tests in the same change.
- A new or renamed persisted key needs its migration, the role notification, and
  reservations on every surface listed under Consumers.
- A collision or reservation change updates `Sources/CLI/CHANGELOG.md`, since
  Transform assignment shares the policy.
- A user-visible change updates `spec/02-features.md` and the dictation shortcut
  amendment in `spec/adr/009-custom-hotkey.md`.
- Settings layout and copy changes need none of the above unless they change a
  stable field.
