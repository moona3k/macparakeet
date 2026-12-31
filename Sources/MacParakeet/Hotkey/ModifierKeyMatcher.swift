import CoreGraphics
import IOKit.hidsystem
import MacParakeetCore

enum ModifierKeyMatcher {
    static let relevantModifierBits: UInt64 = HotkeyTrigger.relevantModifierBits

    static let trackedModifierMasks: CGEventFlags = [
        .maskSecondaryFn, .maskControl, .maskAlternate, .maskShift, .maskCommand,
    ]

    private static let sideSpecificModifierMasks: [UInt16: UInt64] = [
        56: UInt64(NX_DEVICELSHIFTKEYMASK),
        60: UInt64(NX_DEVICERSHIFTKEYMASK),
        59: UInt64(NX_DEVICELCTLKEYMASK),
        62: UInt64(NX_DEVICERCTLKEYMASK),
        58: UInt64(NX_DEVICELALTKEYMASK),
        61: UInt64(NX_DEVICERALTKEYMASK),
        55: UInt64(NX_DEVICELCMDKEYMASK),
        54: UInt64(NX_DEVICERCMDKEYMASK),
    ]

    static func modifierIsPressed(trigger: HotkeyTrigger, flags: CGEventFlags) -> Bool {
        guard trigger.kind == .modifier else { return false }
        if let keyCode = trigger.modifierKeyCode {
            return sideSpecificModifierIsPressed(flags: flags, keyCode: keyCode)
                && !oppositeSideModifierIsPressed(flags: flags, keyCode: keyCode)
        }
        guard let mask = mask(for: trigger.modifierName) else { return false }
        return flags.contains(mask)
    }

    /// Track even a rejected chord until release. A remapper may report
    /// the target's side for the first time when a companion is released.
    /// That transition must not look like a fresh bare press.
    static func tracksModifierPress(
        flags: CGEventFlags, mask: CGEventFlags, keyCode: UInt16?,
        changedKeyCode: UInt16?, previouslyPressed: Bool
    ) -> Bool {
        // A remapper can leave stale device bits behind on release.
        guard flags.contains(mask) else { return false }
        guard let keyCode else { return true }
        if hasOtherModifiers(in: flags, excluding: mask),
            !sideSpecificModifierSideIsPressed(flags: flags, keyCode: keyCode)
        {
            return true
        }
        return sideSpecificModifierIsPressed(
            flags: flags, keyCode: keyCode, changedKeyCode: changedKeyCode, previouslyPressed: previouslyPressed
        )
    }

    static func hasOtherModifiers(in flags: CGEventFlags, excluding allowed: CGEventFlags) -> Bool {
        !flags.intersection(trackedModifierMasks).subtracting(allowed).isEmpty
    }

    static func modifierChordRequiredComponentsArePressed(
        trigger: HotkeyTrigger,
        flags: CGEventFlags
    ) -> Bool {
        trigger.modifierChordRequiredComponentsArePressed(
            flags: flags.rawValue,
            sideSpecificPressed: { sideSpecificModifierIsPressed(flags: flags, keyCode: $0) }
        )
    }

    static func modifierChordMatches(trigger: HotkeyTrigger, flags: CGEventFlags) -> Bool {
        trigger.modifierChordMatches(
            flags: flags.rawValue,
            sideSpecificPressed: { sideSpecificModifierIsPressed(flags: flags, keyCode: $0) }
        )
    }

    static func changedTrackedModifierKeyCodes(
        from previousFlags: CGEventFlags,
        to currentFlags: CGEventFlags
    ) -> Set<UInt16> {
        var changed: Set<UInt16> = []

        for keyCode in HotkeyTrigger.sideSpecificModifierKeyCodes {
            let wasPressed = sideSpecificModifierIsPressed(flags: previousFlags, keyCode: keyCode)
            let isPressed = sideSpecificModifierIsPressed(flags: currentFlags, keyCode: keyCode)
            if wasPressed != isPressed {
                changed.insert(keyCode)
            }
        }

        if previousFlags.contains(.maskSecondaryFn) != currentFlags.contains(.maskSecondaryFn) {
            changed.insert(HotkeyTrigger.canonicalFnKeyCode)
        }

        return changed
    }

    static func sideSpecificModifierIsPressed(flags: CGEventFlags, keyCode: UInt16) -> Bool {
        guard let mask = sideSpecificModifierMasks[keyCode] else { return false }
        return (flags.rawValue & mask) != 0
    }

    static func sideSpecificModifierIsPressed(
        flags: CGEventFlags,
        keyCode: UInt16,
        changedKeyCode: UInt16?,
        previouslyPressed: Bool
    ) -> Bool {
        guard let changedKeyCode else {
            return sideSpecificModifierIsPressed(flags: flags, keyCode: keyCode)
        }
        if sideSpecificModifierSideIsPressed(flags: flags, keyCode: keyCode) {
            return sideSpecificModifierIsPressed(flags: flags, keyCode: keyCode)
        }
        // A remapper can release several modifiers in one event attributed
        // to a different key. Only carry state while the generic flag is set.
        guard let name = HotkeyTrigger.modifierName(forKeyCode: keyCode),
            let mask = mask(for: name), flags.contains(mask)
        else { return false }
        return changedKeyCode == keyCode || previouslyPressed
    }

    static func oppositeSideModifierIsPressed(flags: CGEventFlags, keyCode: UInt16) -> Bool {
        guard let oppositeKeyCode = HotkeyTrigger.oppositeModifierKeyCode(for: keyCode) else { return false }
        return sideSpecificModifierIsPressed(flags: flags, keyCode: oppositeKeyCode)
    }

    static func oppositeSideModifierIsPressed(
        flags: CGEventFlags,
        keyCode: UInt16,
        changedKeyCode: UInt16?
    ) -> Bool {
        guard let changedKeyCode else {
            return oppositeSideModifierIsPressed(flags: flags, keyCode: keyCode)
        }
        guard let oppositeKeyCode = HotkeyTrigger.oppositeModifierKeyCode(for: keyCode) else { return false }
        if sideSpecificModifierSideIsPressed(flags: flags, keyCode: keyCode) {
            return sideSpecificModifierIsPressed(flags: flags, keyCode: oppositeKeyCode)
        }
        // Without side-specific device bits, the current event can only prove
        // which physical modifier changed; it cannot prove the opposite side
        // was already held from an earlier event.
        guard changedKeyCode == oppositeKeyCode,
              let modifierName = HotkeyTrigger.modifierName(forKeyCode: oppositeKeyCode),
              let mask = mask(for: modifierName) else {
            return false
        }
        return flags.contains(mask)
    }

    static func changedTrackedModifierKeyCodes(
        from previousFlags: CGEventFlags,
        to currentFlags: CGEventFlags,
        changedKeyCode: UInt16?
    ) -> Set<UInt16> {
        var changed = changedTrackedModifierKeyCodes(from: previousFlags, to: currentFlags)
        guard let changedKeyCode else { return changed }
        if HotkeyTrigger.isFnKeyCode(changedKeyCode) {
            changed.insert(HotkeyTrigger.canonicalFnKeyCode)
        } else if HotkeyTrigger.modifierComponent(forKeyCode: changedKeyCode) != nil {
            changed.insert(changedKeyCode)
        }
        return changed
    }

    private static func sideSpecificModifierSideIsPressed(flags: CGEventFlags, keyCode: UInt16) -> Bool {
        guard let oppositeKeyCode = HotkeyTrigger.oppositeModifierKeyCode(for: keyCode),
              let mask = sideSpecificModifierMasks[keyCode],
              let oppositeMask = sideSpecificModifierMasks[oppositeKeyCode] else {
            return false
        }
        return (flags.rawValue & (mask | oppositeMask)) != 0
    }

    static func mask(for name: String?) -> CGEventFlags? {
        switch name {
        case "fn": return .maskSecondaryFn
        case "control": return .maskControl
        case "option": return .maskAlternate
        case "shift": return .maskShift
        case "command": return .maskCommand
        default: return nil
        }
    }
}

/// Tracks companions of a single push-to-talk modifier. A press can inherit
/// existing modifiers, but it can never acquire more exemptions while held.
struct PreheldModifiers {
    private static let minimumAgeMs: UInt64 = 100
    private static let masks: [CGEventFlags] = [
        .maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn,
    ]
    private var downSince: [UInt64: UInt64] = [:]
    // Include timer snapshots in side transitions without advancing the
    // manager's flagsChanged history ahead of queued key events.
    private var lastObservedFlags: CGEventFlags = []
    private var timerSampleMs: UInt64?
    // Keep the original set so a delayed key-up remains harmless even
    // after a timer snapshot has already revoked the exemption.
    private(set) var inherited: CGEventFlags = []
    private(set) var allowed: CGEventFlags = []
    private(set) var pressStartedMs: UInt64?
    var awaitingReleaseEvent = false

    mutating func observeTimer(
        _ flags: CGEventFlags, at timestampMs: UInt64, heldPeers: HotkeyPeerInputPolicy
    ) -> CGEventFlags {
        timerSampleMs = timestampMs
        return observe(flags, changedKeyCode: nil, timestampMs: timestampMs, heldPeers: heldPeers)
    }

    /// Older release events can only remove keys from the newer snapshot.
    /// Never restore a companion or side whose release the timer already saw.
    mutating func consumeQueuedRelease(_ flags: CGEventFlags, at timestampMs: UInt64) -> Bool {
        guard let timerSampleMs, timestampMs <= timerSampleMs else { return false }
        lastObservedFlags.formIntersection(flags)
        allowed.formIntersection(flags)
        for mask in Self.masks where !flags.contains(mask) {
            downSince[mask.rawValue] = nil
        }
        return true
    }

    /// Returns newly pressed sides not claimed by another shortcut.
    @discardableResult
    mutating func observe(
        _ flags: CGEventFlags, changedKeyCode: UInt16?,
        timestampMs: UInt64, heldPeers: HotkeyPeerInputPolicy
    ) -> CGEventFlags {
        let previous = lastObservedFlags
        lastObservedFlags = flags
        var added = flags.subtracting(previous)
        var unclaimedSides: CGEventFlags = []
        // A second side can come down without changing the generic flag.
        for code in HotkeyTrigger.sideSpecificModifierKeyCodes {
            guard let mask = ModifierKeyMatcher.mask(for: HotkeyTrigger.modifierName(forKeyCode: code)),
                flags.contains(mask)
            else { continue }
            let wasDown = ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: previous, keyCode: code)
            let isDown = ModifierKeyMatcher.sideSpecificModifierIsPressed(flags: flags, keyCode: code)
            // A remapper may reveal a single side of an already-held
            // modifier when a different key changes. That is not a new press.
            if !wasDown, isDown, previous.contains(mask), changedKeyCode != code,
                !ModifierKeyMatcher.oppositeSideModifierIsPressed(flags: previous, keyCode: code),
                !ModifierKeyMatcher.oppositeSideModifierIsPressed(flags: flags, keyCode: code)
            {
                continue
            }
            if !wasDown && (isDown || changedKeyCode == code) {
                added.insert(mask)
                // A peer on the other side must not revoke the existing exemption.
                if !heldPeers.claimsModifierKeyCode(code) { unclaimedSides.insert(mask) }
            }
        }
        for mask in Self.masks {
            if !flags.contains(mask) {
                downSince[mask.rawValue] = nil
            } else if added.contains(mask) || downSince[mask.rawValue] == nil {
                downSince[mask.rawValue] = timestampMs
            }
        }
        allowed.formIntersection(flags)
        allowed.subtract(unclaimedSides)
        return unclaimedSides
    }

    mutating func beginIfStable(_ companions: CGEventFlags, at timestampMs: UInt64) -> Bool {
        for mask in Self.masks where companions.contains(mask) {
            guard let start = downSince[mask.rawValue], timestampMs >= start,
                timestampMs - start >= Self.minimumAgeMs
            else { return false }
        }
        inherited = companions
        allowed = companions
        pressStartedMs = timestampMs
        return true
    }

    mutating func endPress() {
        awaitingReleaseEvent = false
        timerSampleMs = nil
        inherited = []
        allowed = []
        pressStartedMs = nil
    }
}
