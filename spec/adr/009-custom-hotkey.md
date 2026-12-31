# ADR-009: Custom Hotkey Support

> Status: **ACCEPTED** | Date: 2026-03-02

## Context

MacParakeet's hotkey system used a `TriggerKey` enum that only supported 5 modifier keys (Fn, Control, Option, Shift, Command) via a dropdown picker. The architecture monitored `flagsChanged` events exclusively, making regular keys like End, F13, Home, etc. undetectable.

A customer with a mechanical keyboard requested mapping dictation to the "End" key, which was impossible with the enum-based design.

## Decision

Replace `TriggerKey` enum with a `HotkeyTrigger` struct that supports both modifier keys and regular key codes via a "record a shortcut" UI.

### Key Design Choices

1. **Initial single-key model** — The original design avoided key combos because common combos conflict with system shortcuts and created ambiguity for shared double-tap/hold detection. The chord-support amendments below add explicit modifier+key and modifier-only shortcuts.

2. **`HotkeyTrigger` struct with `kind` discriminator** — A `.modifier` vs `.keyCode` discriminator cleanly separates the two event detection paths while sharing the same state machine.

3. **Event swallowing for regular key triggers** — When a non-modifier key is the trigger, `keyDown`/`keyUp` events are swallowed (return `nil` from CGEvent callback) to prevent the key from reaching the active app. Modifier triggers continue to pass through.

4. **No bare-tap filtering for regular keys** — The "bare-tap" problem (Ctrl+C shouldn't trigger on Ctrl release) is modifier-specific. Regular keys have no chord ambiguity.

5. **Escape permanently reserved** — Cannot be assigned as hotkey. Preserves the cancel-dictation escape hatch.

6. **Edge detection for key-repeat** — macOS sends repeated `keyDown` for held keys. A `triggerKeyIsPressed` boolean ignores repeats, mirroring the existing `targetModifierWasPressed` pattern for modifiers.

7. **Backward-compatible UserDefaults** — New format is JSON; legacy plain strings ("fn", "control") are auto-detected and work seamlessly for upgrading users.

8. **Warning-not-blocking for typing keys** — Space, Return, Tab, arrow keys, and letter/number keys show a warning but are accepted. Only Escape is blocked.

## Consequences

- Users can assign any single key (F13, End, Home, etc.) as the dictation hotkey
- The state machine (`FnKeyStateMachine`) is unchanged — it's already key-agnostic
- `HotkeyManager` branches on `trigger.kind` to handle modifier vs keyCode event paths
- Settings UI uses a "record a shortcut" pattern instead of a dropdown picker
- Upgrading users with legacy `TriggerKey` values in UserDefaults will seamlessly continue working

## Amendment: Chord Hotkey Support (2026-03-13)

### Context

Community issue #17 requested modifier+key combos (e.g., Cmd+9) because Logitech mice can map buttons to keyboard shortcuts but not to single keys like F13. Chords are the standard macOS hotkey pattern — lower risk than single-key triggers and solve the mouse-mapping problem cleanly.

### Changes

1. **New `.chord` kind** added to `HotkeyTrigger.Kind` — stores `chordModifiers: [String]` (e.g. `["command"]`) alongside `keyCode`.
2. **Release-any-part stops** — For hold-to-talk with Cmd+9, releasing either Cmd or 9 ends dictation.
3. **Key swallowed, modifiers passed** — The trigger key event is swallowed; modifier flag changes pass through to the active app.
4. **Relevant modifier bits only** — Mask to 5 relevant bits (fn⌃⌥⇧⌘) before comparing. Caps Lock, NumPad, etc. are stripped. Exactness of modifier+key chords is settled by the 2026-10-12 amendment.
5. **Fn allowed in key chords** — Fn+Space is supported as a custom hands-free dictation shortcut. The default dictation behavior is a shared bare-Fn gesture preset: double-tap Fn for hands-free and hold Fn for push-to-talk.
6. **FnKeyStateMachine unchanged** — Key-agnostic. Chords generate role-specific down/up signals, including hands-free single-tap toggle and hold-to-talk.
7. **Modifier names stored as `[String]`** — Not raw `CGEventFlags.rawValue` (has phantom bits). Readable JSON: `{"kind":"chord","keyCode":25,"chordModifiers":["command"]}`.
8. **HotkeyRecorderView two-phase capture** — Held modifiers show as preview (e.g. "⌘..."); pressing a key with modifiers held creates a chord; releasing all modifiers without a key press creates a bare modifier trigger.
9. **Validation** — Chords are `.allowed` by default. Escape blocked. Cmd+Tab and Cmd+Space warned (system intercepts them).
10. **Shared dictation gestures** — Hands-free and push-to-talk may share the exact same trigger, in which case that trigger uses the combined gesture model: hold for push-to-talk, double-tap for hands-free, and tap again to stop hands-free. Settings still blocks overlapping but non-identical triggers (for example, generic Command vs Right Command, or Right Command vs Right Command+Right Option). Legacy single-hotkey installs migrate to the shared default gesture when appropriate, or to distinct shortcuts where possible.

### Original decision preserved

Single-key triggers (`.modifier` and `.keyCode`) continue to work exactly as before. Chords are additive.

## Amendment: Modifier-Only Chord Hotkey Support (2026-05-09)

### Context

Community issue #234 requested hotkeys such as Right Command+Right Option. The existing model supported single modifiers, side-specific single modifiers, standalone keys, and modifier+key chords, but not combinations made only of modifiers.

### Changes

1. **New `.modifierChord` kind** added to `HotkeyTrigger.Kind` — stores 2+ `ModifierComponent` values, each with a generic modifier name and optional physical key code for left/right specificity.
2. **Exact modifier-set matching** — Modifier-only chords trigger only when the configured modifier set is pressed. Extra Control/Option/Shift/Command keys interrupt the bare-tap gesture instead of also matching a smaller chord.
3. **Side-specific components** — Advanced recording can persist combinations such as Right Option+Right Command, while normal recording persists generic Option+Command behavior.
4. **Shared matching helper** — Dictation hotkeys and auxiliary shortcuts use the same side-specific modifier masks so generic and physical-side behavior stays consistent.
5. **Overlap detection replaces equality-only conflicts** — Settings and runtime startup reject physically overlapping shortcuts, including generic-vs-side-specific overlaps and bare-key-vs-modifier+key chord collisions.
6. **Fn remains excluded** — Fn/Globe stays bare-modifier-only and is not valid inside modifier-only chords.

### Original decision preserved

Existing `.modifier`, `.keyCode`, and `.chord` persisted values decode unchanged. Modifier-only chords are additive and use the existing key-agnostic gesture controller for the configured role semantics.

## Amendment: Accessibility grant recovery (2026-09-07)

A running app can fail to install its global event taps before Accessibility is
granted. The shared permission refresh must notify the app when access changes
from unavailable to granted, including the first successful check after startup.
The app retries configured dictation, auxiliary and Transform shortcuts through
their existing lifecycle methods. Repeated granted checks do not restart taps,
and shortcut recording keeps production listeners suspended until it finishes.
Permission status refreshes on application activation as well as the existing
Settings polling. While Accessibility is denied, the app additionally re-checks
only that permission on the Settings polling interval, so granting access while
MacParakeet stays in the background with Settings closed still restores the
shortcuts. The watch stops once access is granted and restarts if it is revoked.

## Amendment: Optional Escape cancel (2026-09-21)

Escape stays blocked as a dictation hotkey. Cancel-on-Escape remains the default (`escapeCancelsDictation`). Turning it off leaves Escape for the front app during a live take and does not cancel that take. A pending hold or second-tap window that has not started a take still clears. Idle overlay dismiss, the meeting countdown toast, and the Settings hotkey recorder are unchanged.

## Amendment: Event taps off the main run loop (2026-09-24)

macOS holds each keyboard event until a filtering tap's callback returns. With
taps on the main run loop, a MacParakeet UI stall delayed typing in every other
app (#1142). All `CGEvent` taps now run on one dedicated thread
(`EventTapThread`, via `BackgroundEventTap`), which never waits on the main
thread.

- Auxiliary shortcuts and the Transforms registry match on the tap thread; their
  triggers hop to the main actor.
- `HotkeyManager` decides on the tap thread only whether to consume an event,
  which depends on the trigger and the event stream alone. It forwards every
  event to the main queue in order, where the gesture state machine, timers and
  coordinator callbacks run unchanged. A per-start generation drops events a
  stopped tap already queued.
- The Transforms registry installs its tap only while a binding exists.

Tap options, masks and consumed keys are unchanged. A main-thread stall now
delays only gesture processing, not other apps' input.

## Amendment: Additional dictation shortcuts (2026-10-02)

Issue #1197 adds one optional second trigger per ordinary dictation role. Both
pairs are active simultaneously; there is no keyboard identity detection or
per-device profile. Settings groups these under Additional shortcuts, reusing
the recorder, validation, and disable action. Each pair independently retains
the existing shared-trigger hold/double-tap semantics. Overlaps across pairs are
blocked instead of installing duplicate listeners, as are chords on one terminal
key between the additional pair and the primary pair or AI polish. The existing
coordinator plans and owns all managers; no second dictation engine or capture
flow is added.
Hold-to-talk restoration is restricted to its owning trigger; input from the
other accepted shortcuts does not interrupt a held take, while either
ordinary hands-free shortcut can stop a persistent take. AI-polish remains a
separate invocation policy. See `spec/contracts/dictation-shortcuts.md`.

## Amendment: Exact modifier+key chords (2026-10-12)

Issue #1237. A configured dictation chord such as ⌘D also fired for ⇧⌘D, and
the key was swallowed. Dictation had matched "required modifiers are present,"
which also tolerated the phantom fn bit on hardware F-keys. Meeting, file, and
YouTube shortcuts already exact-matched and ignored only that phantom bit.

Modifier+key chords now use that exact match (`chordEventMatches`) for
both starting and swallowing. Extra Control, Option, Shift, Command, or Fn
does not fire the chord, and the key reaches the front app. A function-family
chord that does not require fn still ignores `NX_SECONDARYFNMASK` on its own
key event. After the chord is down, release-any-part is unchanged: losing a
required modifier or the trigger key stops push-to-talk, and adding a modifier
does not. Tap recovery still asks whether the required modifiers remain down.


## Amendment: Separate generated keyboard output from Fn admission (2026-10-30)

Issue #1286 showed that a stale session key can indefinitely reject bare Fn.
Native fault injection found that posting at the HID entry point contaminates
both Quartz tables, regardless of source ID, and survives producer exit.
Posting at the session entry point leaves HID key state unchanged.

Application-generated keyboard input therefore uses marked session events, and
bare-Fn key admission reads HID state. Own events are ignored before hotkey
consumption or gesture/release bookkeeping. Custom-trigger, peer recovery,
modifier flags, clipboard restoration, and layout resolution retain their
existing policies. The streaming marker remains compatible.

This prevents our own direct injection from creating the admission veto. It
does not automatically repair old or third-party HID contamination: retain
observed-release recovery, and never synthesize an unconditional release or
expire real held keys. Physical input and Jump Desktop acceptance remain
separate from the measured runner boundary. See the
[experiment](../../docs/research/2026-10-30-1286-quartz-state/README.md) and
[shortcut contract](../contracts/dictation-shortcuts.md).

## Amendment: Bare modifier shortcuts and pre-held modifiers (2026-12-25)

Remappers can send an entire chord such as Hyper in a single event and
attribute its release to a different key (#1360). Bare Control, Option, Shift and
Command shortcuts reject simultaneous modifiers and wait for release before
accepting another press. Clearing the generic flag ends the press even if
a device-side bit lingers.

For push-to-talk, a fresh trigger press can inherit modifiers already held
for at least 100 ms. This lets users dictate while holding another modifier
and filters out closely spaced events from a single chord. The interval uses
observed key-down times and adds no startup delay. A modified tap could be
part of an ordinary keyboard shortcut, so it never arms a double tap or
starts or stops hands-free recording. Immediate global actions also require
an isolated press. Passive Fn keeps its existing admission rules.

If the event tap misses the release, a later snapshot cannot establish how
long the trigger was held. Discard a provisional modified press in this case.
A confirmed hold still respects interference seen in any recovery snapshot.
Recovery interrupts pending or active holds as soon as it sees interference.
Since timers can fire before recovery, they recheck the required modifier or
full modifier-only chord before starting or confirming a hold. For a single
side-specific trigger, a generic flag alone cannot establish that the configured
side is down. When side bits are absent, check that key in the combined session.

A clean recovery preserves the original deadline for an unmodified press.
Before re-enabling a disabled tap, count the interruption. The timers for a
modified shared press reject a disabled tap or an interruption that the main
queue has yet to process. For a shared single modifier, a timer may see
the trigger up before its release is delivered. Allow one 100 ms wait on
a healthy tap. At startup a bare press can wait without opening the mic.
At the hold deadline a provisional take can wait with or without pre-held
modifiers. Delayed companion releases do not consume or extend this window.
On timeout, forget the press and discard any provisional audio. Dedicated
`holdOnly` shortcuts skip this wait.

A timer can also see a second press before the first release arrives.
Use the duration of the original press when its release is delivered,
even after timer confirmation. Short modified presses discard silently.
Short bare presses retain their double-tap behavior. A replacement listener
uses the same side evidence as the timer to recognize an ongoing hold.
If only the opposite side remains down for a peer, wait for the owner's
release just as when the generic modifier flag clears. At the hold deadline,
also wait when neither side bit is present and the session reports the
configured key up. A shared modifier-only chord may wait for its first
required release at that deadline if no unclaimed modifier is down.
The full chord is still required to start capture.

Process queued releases before sampling the keyboard. An observed companion
release ends its exemption, even when only a timer saw it and a peer still
holds the opposite side. If the tap reports an interruption, a held snapshot
cannot rule out a release and re-press during the gap. A shared shortcut
with pre-held modifiers therefore needs a fresh press if it was still
unconfirmed. Discard provisional audio silently. When listeners change,
finish an already pending stop immediately. For single modifiers and
modifier-only chords, process queued input in order until the take ends.
A different key cannot qualify a pending single-modifier hold. After timer
confirmation, a remapped release still ends the original press and can
reveal that it was short. For a valid queued release, the replacement
owner starts the normal audio tail. For an ongoing confirmed
hold, transfer its exemptions to the matching owner and recheck them
against the current keyboard state.
If the owner cannot install, end the hold before displaying the alert.

See the [dictation shortcut contract](../contracts/dictation-shortcuts.md#bare-modifier-presses)
for side detection, recovery and peer handling.
