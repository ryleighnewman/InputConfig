#if os(macOS)
import Foundation
import CoreGraphics
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreAudio
import AudioToolbox

/// Simulates keyboard and mouse input on macOS using CGEvent.
///
/// IMPORTANT: Accessibility permission is tracked per code signature.
/// During development with ad-hoc signing (CODE_SIGN_IDENTITY = "-"),
/// you must re-grant permission in System Settings after each rebuild.
/// Remove old entries and re-add the newly built app.
final class InputSimulator: @unchecked Sendable {
    static let shared = InputSimulator()

    private var pressedKeys: Set<Int> = []
    private var pressedMouseButtons: Set<Int> = []
    /// Who holds each pressed key and button: a row's bindKey, its hold
    /// action or macro, or "" for callers that do not say. Two rows that
    /// both hold W keep it down until the second lets go; before, releasing
    /// either one released it for both. A repeat press by the same holder
    /// changes nothing, so a key can never be left counted down.
    private var keyHolders: [Int: Set<String>] = [:]
    private var mouseHolders: [Int: Set<String>] = [:]

    /// Cached event source for synthetic events. Created once on first
    /// access. Previously this was a computed property, which meant
    /// every key press / mouse motion / scroll wheel call paid the
    /// CGEventSource initialization cost. On a turbo-firing or
    /// joystick-as-mouse preset that was many hundreds of allocations
    /// per second.
    ///
    /// Made at init, not lazily: the motion pump's thread and the main
    /// thread could both touch a lazy property first and race to create it.
    private let eventSource: CGEventSource? = CGEventSource(stateID: .hidSystemState)

    /// Magic marker we stamp onto every `CGEvent` we post via this class.
    /// `ExternalInputDeviceService`'s `CGEventTap` reads back this field
    /// and ignores any event carrying this marker - that's how we
    /// guarantee a binding's keyboard OUTPUT can't loop back as keyboard
    /// INPUT and trigger itself. "INPUTC01" in ASCII.
    static let ownEventMarker: Int64 = 0x49_4E_50_55_54_43_30_31

    /// Posted on the main thread after something outside the engine let
    /// go of every key and button this app was holding: the freeze
    /// watchdog once main answers again, and the Accessibility service
    /// when the permission is taken away. The simulator's own held sets
    /// are already empty by then; the engine observes this to square its
    /// bookkeeping (toggle latches, turbo, in-flight macros, notes, held
    /// lights, drive keys) the way its pause edge does, so a toggled row
    /// does not stay logically on with its key up. `userInfo["reason"]`
    /// says which.
    static let outputsForcedReleaseNotification = Notification.Name("InputConfig.OutputsForcedRelease")

    /// Post a CGEvent we created, after stamping our marker so the
    /// CGEventTap consumer can recognize and skip it. All post call sites
    /// in this file go through here.
    ///
    /// Posts at `.cghidEventTap`, so every app, games included, receives the
    /// event the way it receives one from a keyboard or mouse. macOS still
    /// requires the Accessibility permission for this app to post events;
    /// the app asks for it and explains why before any preset runs.
    /// When this app last posted each kind of event (system uptime), so Tap
    /// the Mac's typing guard can tell the app's own clicks and keys from a
    /// person's. Per kind: one shared time was overwritten by the mouse-up
    /// or pointer move that followed, and the app's own click then read as
    /// a person clicking.
    private static let lastPostLock = NSLock()
    nonisolated(unsafe) private static var lastPostAt: [UInt32: TimeInterval] = [:]
    static func lastPostUptime(of type: CGEventType) -> TimeInterval {
        lastPostLock.lock(); defer { lastPostLock.unlock() }
        return lastPostAt[type.rawValue] ?? 0
    }
    static func notePost(_ type: CGEventType) {
        lastPostLock.lock()
        lastPostAt[type.rawValue] = ProcessInfo.processInfo.systemUptime
        lastPostLock.unlock()
    }

    fileprivate func taggedPost(_ event: CGEvent) {
        Self.notePost(event.type)
        event.setIntegerValueField(.eventSourceUserData, value: Self.ownEventMarker)
        #if DEBUG
        if let sink = Self.debugEventSink { sink(event); return }
        #endif
        event.post(tap: .cghidEventTap)
    }

    #if DEBUG
    /// Tests only: when set, events are handed here instead of posted, so a
    /// test can read exactly what would have gone out without typing into or
    /// moving anything on the Mac. Never compiled into Release.
    /// It runs under mouseLock, so it must only record: a sink that calls
    /// back into the simulator's mouse methods deadlocks the bench.
    nonisolated(unsafe) static var debugEventSink: ((CGEvent) -> Void)?
    /// Tests only: stands in for the HID flags state, so the keyboard's part
    /// of a mouse event's flags can be set without holding a key.
    nonisolated(unsafe) static var debugPhysicalFlags: UInt64?
    /// Tests only: stands in for the mouse's own buttons, so a case's
    /// placement is not read as a drag while a person clicks.
    nonisolated(unsafe) static var debugHardwareButtonsDown: Bool?
    /// Tests only: the flags a mouse event would carry now.
    func debugMouseFlags(includingStandalone: Bool) -> CGEventFlags {
        cachedMouseEventFlags(includingStandalone: includingStandalone)
    }
    /// Tests only: as if this app had just moved the modifier.
    func debugNoteOwnModifierChange(_ code: Int) {
        lastOwnModifierChange[code] = CFAbsoluteTimeGetCurrent()
        refreshMouseFlagsCache()
    }
    #endif

    // MARK: - Keyboard Simulation

    /// Modifiers held by a row that presses nothing else: a button mapped to
    /// Shift or Command on its own, or a macro's Down step. Those combine
    /// with whatever else is pressed, the way a key held on a keyboard does.
    /// Kept per owner: a modifier first held alone and then also by a chord
    /// row stayed standalone after its lone row let go, so a third button
    /// pressed during the chord picked it up (Space became Command Space).
    private var standaloneModifiers: [Int: Set<String>] = [:]
    /// For each held key that is not a modifier, the modifiers of its own
    /// row (Command for a Command C row). Absent for a press from a caller
    /// that does not say (the test bench, drive mode), which keeps the old
    /// rule of taking every held modifier.
    private var keyScopes: [Int: Set<Int>] = [:]
    /// Each holder's own scope: when one row lets go of a key another still
    /// holds, the key goes on with that row's modifiers.
    private var ownerScopes: [Int: [String: Set<Int>]] = [:]

    /// Press a key.
    ///
    /// `chord` is every key code of the row doing the pressing, its
    /// modifiers and its key together. With it, a key carries the modifiers
    /// of its own row plus any modifier a row holds on its own, and nothing
    /// else. Before, a key carried every modifier any row held: press a
    /// Command V button and, before letting go of it, a Space button, and
    /// the Space went out as Command Space, which opens Spotlight; a Return
    /// became Command Return. Quick presses across buttons came out as a
    /// jumble of shortcuts.
    /// The virtual key for a HID code. A letter in a Command or Control
    /// shortcut goes to the key that types that letter on the current
    /// layout, since macOS matches shortcuts by letter: posted by its US
    /// position, Select All was Command Q on a French keyboard and Undo was
    /// Command W. Plain keys and Option or Shift chords keep their position
    /// (games read keys by where they are).
    /// The same goes for the punctuation shortcuts (Command = and Command -
    /// for zoom, Command [ and ], Command comma for Settings, and so on):
    /// each goes to the key that types its character with Command on this
    /// layout, when there is one; one that needs Shift there keeps its
    /// position.
    ///
    /// With Settings, Keyboard output, "Keys follow the keyboard layout"
    /// on, a plain letter, digit or punctuation key goes to the key that
    /// types it on this layout too (on French AZERTY, A types a, not q),
    /// when the layout has an unshifted key for it; otherwise it keeps its
    /// position. Off by default: games read keys by position, so a WASD
    /// row stays on the same physical keys on every layout.
    private func virtualCode(for hidCode: Int, scope: Set<Int>?) -> Int? {
        // fn with an arrow or Delete is Home, End, Page Up, Page Down or
        // Forward Delete on a Mac keyboard. The fn flag alone does not do
        // that to a posted key (the system reads the arrow as an arrow), so
        // the chord goes to the key fn would have made it.
        if let scope, scope.contains(KeyCodeMap.globeFnCode), let remapped = Self.fnRemappedKeys[hidCode] {
            return remapped
        }
        let base = KeyCodeMap.hidToVirtualKeyCode[hidCode]
        let shortcut = scope.map { !$0.isDisjoint(with: Self.shortcutModifiers) } ?? false
        if shortcut, let character = Self.shortcutCharacter(hidCode) {
            if let known = layoutLetterKeys[hidCode] { return known ?? base }
            let found = SystemActionService.virtualKey(typing: character, command: true)
            layoutLetterKeys[hidCode] = .some(found)
            return found ?? base
        }
        guard !shortcut, UserDefaults.standard.bool(forKey: Self.followLayoutKey),
              let character = Self.shortcutCharacter(hidCode) ?? Self.digitCharacter(hidCode) else { return base }
        if let known = layoutPlainKeys[hidCode] { return known ?? base }
        let found = SystemActionService.plainVirtualKey(typing: character)
        layoutPlainKeys[hidCode] = .some(found)
        return found ?? base
    }

    /// The setting that sends plain keys by what they type on the layout.
    nonisolated static let followLayoutKey = "InputConfig.keysFollowLayout"

    /// The virtual key an fn chord sends instead, by HID code: Left, Right,
    /// Up and Down to Home, End, Page Up and Page Down; Delete to Forward
    /// Delete.
    private static let fnRemappedKeys: [Int: Int] = [
        80: kVK_Home, 79: kVK_End, 82: kVK_PageUp, 81: kVK_PageDown, 42: kVK_ForwardDelete,
    ]

    /// Whether `virtualCode` sends this key by the character it types on a
    /// US keyboard: a letter or mark in a Command or Control shortcut, or a
    /// plain letter, digit or mark with Keys follow the keyboard layout on,
    /// and only when this layout has a key for that character (otherwise
    /// the key goes out by position). For naming outputs the way they go out.
    static func sendsByCharacter(_ hidCode: Int, inShortcut: Bool) -> Bool {
        let character: Character?
        if inShortcut { character = shortcutCharacter(hidCode) }
        else if UserDefaults.standard.bool(forKey: followLayoutKey) {
            character = shortcutCharacter(hidCode) ?? digitCharacter(hidCode)
        } else { character = nil }
        guard let character else { return false }
        return KeyLabelCache.typable(character, command: inShortcut) {
            (inShortcut ? SystemActionService.virtualKey(typing: character, command: true)
                        : SystemActionService.plainVirtualKey(typing: character)) != nil
        }
    }

    /// The digit a HID code types on a US keyboard (1 to 9, then 0).
    private static func digitCharacter(_ hidCode: Int) -> Character? {
        guard (30...39).contains(hidCode) else { return nil }
        return hidCode == 39 ? "0" : Character(String(hidCode - 29))
    }

    /// Each plain key's key on the current layout, found once per layout.
    private var layoutPlainKeys: [Int: Int?] = [:]

    /// The character a HID code types on a US keyboard, for the keys whose
    /// shortcuts macOS matches by character: the letters and the
    /// punctuation keys (not the ` key, whose window shortcut follows its
    /// position).
    private static func shortcutCharacter(_ hidCode: Int) -> Character? {
        if (4...29).contains(hidCode) { return Character(UnicodeScalar(UInt8(97 + hidCode - 4))) }
        let punctuation: [Int: Character] = [45: "-", 46: "=", 47: "[", 48: "]", 49: "\\", 51: ";",
                                             52: "'", 54: ",", 55: ".", 56: "/"]
        return punctuation[hidCode]
    }

    /// The virtual key each held key went down on, so it comes up on the
    /// same one: worked out again at release, a layout switched while the
    /// key was held sent the release to a different key and left the first
    /// one down.
    private var postedKeys: [Int: Int] = [:]

    /// Command and Control, left and right.
    private static let shortcutModifiers: Set<Int> = [224, 228, 227, 231]
    /// Each letter's key on the current layout, found once per layout.
    private var layoutLetterKeys: [Int: Int?] = [:]
    private var layoutObserver: NSObjectProtocol?

    /// Also called when the stop registers at launch: installed only on the
    /// first key sent, a layout switch before that left the stop's chord on
    /// the old layout's period key.
    func watchLayout() {
        guard layoutObserver == nil else { return }
        layoutObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.Carbon.TISNotifySelectedKeyboardInputSourceChanged"),
            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.layoutLetterKeys.removeAll()
                self?.layoutPlainKeys.removeAll()
                EmergencyStopService.shared.refreshRegistration()
            }
        }
    }

    func keyDown(_ hidCode: Int, chord: [Int]? = nil, owner: String = "", repeats: Bool = false) {
        watchLayout()
        defer { refreshMouseFlagsCache() }
        keyHolders[hidCode, default: []].insert(owner)
        let isModifier = modifierFlags(for: hidCode) != nil
        if repeats && !isModifier { repeatOwners[hidCode, default: []].insert(owner) }
        let scope: Set<Int>? = chord.map { Set($0.filter { self.modifierFlags(for: $0) != nil }) }
        if let scope, !isModifier { ownerScopes[hidCode, default: [:]][owner] = scope }
        // A modifier held by a switcher shortcut (Command Tab, Command `)
        // lends itself like one held alone: holding the switcher open and
        // pressing arrows or Return on other buttons is how it is used, and
        // the App Switcher preset depends on it, as in 1.5.
        if isModifier, chord.map({ keys in
            keys.allSatisfy { self.modifierFlags(for: $0) != nil } || keys.contains { Self.switcherKeys.contains($0) }
        }) ?? true {
            standaloneModifiers[hidCode, default: []].insert(owner)
        }
        if pressedKeys.contains(hidCode) {
            // Already down for another row. A second row pressing the same
            // key with other modifiers (Command Z held, Command Shift Z
            // pressed) still gets its shortcut: the key goes up and comes
            // down again with this row's modifiers. The same key with the
            // same modifiers (two buttons that both hold W) just stays down.
            // No stored scope (drive mode, the test bench) is the same as an
            // empty one: W held by drive mode and pressed by a plain W row
            // blipped up and down for nothing.
            // Caps Lock toggles on its press, so it is never blipped for a
            // new scope and never repeats: it just stays down.
            guard !isModifier, let scope, (keyScopes[hidCode] ?? []) != scope,
                  hidCode != KeyCodeMap.globeFnCode,
                  let virtualCode = virtualCode(for: hidCode, scope: scope),
                  virtualCode != kVK_CapsLock else {
                // Held already by a row without repeat: this row's repeat
                // still starts, instead of being dropped.
                if repeats, !isModifier, repeatTimers[hidCode] == nil,
                   let virtualCode = postedKeys[hidCode] ?? KeyCodeMap.hidToVirtualKeyCode[hidCode],
                   virtualCode != kVK_CapsLock {
                    startRepeat(hidCode, virtualCode: virtualCode)
                }
                return
            }
            postPlainKey(postedKeys[hidCode] ?? self.virtualCode(for: hidCode, scope: keyScopes[hidCode]) ?? virtualCode, down: false,
                         modifiers: scopedModifierFlags(keyScopes[hidCode]))
            keyScopes[hidCode] = scope
            postedKeys[hidCode] = virtualCode
            postPlainKey(virtualCode, down: true, modifiers: scopedModifierFlags(scope))
            // The second row's repeat starts here as it does on a fresh
            // press: re-scoped by a Shift row, Down Arrow went out once.
            if repeats, repeatTimers[hidCode] == nil, virtualCode != kVK_CapsLock { startRepeat(hidCode, virtualCode: virtualCode) }
            return
        }
        pressedKeys.insert(hidCode)
        if (224...231).contains(hidCode) { mirrorOwnModifierBits() }
        if !isModifier {
            if let scope { keyScopes[hidCode] = scope } else { keyScopes.removeValue(forKey: hidCode) }
        }

        // Globe / fn is a pure modifier here. Posting a real fn key event would
        // trigger whatever single-press action the user has assigned to it, so
        // it only ever decorates the keys pressed alongside it.
        if hidCode == KeyCodeMap.globeFnCode { return }

        if let virtualCode = virtualCode(for: hidCode, scope: scope) {
            if isModifier {
                lastOwnModifierChange[hidCode] = CFAbsoluteTimeGetCurrent()
                postModifierChange(virtualCode, down: true)
            } else {
                postedKeys[hidCode] = virtualCode
                postPlainKey(virtualCode, down: true, modifiers: scopedModifierFlags(scope))
                // Caps Lock toggles once on the press; a repeat has nothing to send.
                if repeats, virtualCode != kVK_CapsLock { startRepeat(hidCode, virtualCode: virtualCode) }
            }
        } else {
            postSpecialKey(hidCode, keyDown: true)
        }
    }

    // MARK: Key repeat

    /// Held keys repeat like a real key does, after the Mac's own Delay
    /// Until Repeat and at its Key Repeat rate (Keyboard settings), so a
    /// D-pad on Down Arrow walks down a list and a button on Delete keeps
    /// deleting. Rows can turn it off for games that count repeats as
    /// presses. Repeats carry the autorepeat flag, as a keyboard's do.
    private var repeatTimers: [Int: DispatchSourceTimer] = [:]
    /// The rows that asked a held key to repeat. The repeat stops when the
    /// last of them lets go, even while a row set not to repeat still
    /// holds the key.
    private var repeatOwners: [Int: Set<String>] = [:]

    private func startRepeat(_ hidCode: Int, virtualCode: Int) {
        // One key repeats at a time, the last one pressed, as on a Mac
        // keyboard: a D-pad diagonal held on two arrows sent both,
        // interleaved.
        for (_, timer) in repeatTimers { timer.cancel() }
        repeatTimers.removeAll()
        let delay = max(0.1, NSEvent.keyRepeatDelay)
        let interval = max(0.015, NSEvent.keyRepeatInterval)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            // The key the press is down on now: a re-scoped press (Command A
            // over a held A) moved it, and repeating the old one sent Command Q
            // on AZERTY.
            let current = self?.postedKeys[hidCode] ?? virtualCode
            guard let self, self.pressedKeys.contains(hidCode),
                  let event = CGEvent(keyboardEventSource: self.eventSource,
                                      virtualKey: CGKeyCode(current), keyDown: true) else {
                self?.stopRepeat(hidCode)
                return
            }
            var flags = self.scopedModifierFlags(self.keyScopes[hidCode])
            flags.formUnion(self.keyOwnFlagBits(current))
            flags.insert(.maskNonCoalesced)
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            self.taggedPost(event)
        }
        repeatTimers[hidCode] = timer
        timer.resume()
    }

    private func stopRepeat(_ hidCode: Int) {
        repeatTimers.removeValue(forKey: hidCode)?.cancel()
    }

    func keyUp(_ hidCode: Int, owner: String = "") {
        defer { refreshMouseFlagsCache() }
        guard pressedKeys.contains(hidCode) else { keyHolders.removeValue(forKey: hidCode); return }
        // This owner no longer holds it on its own, even if a chord row
        // keeps the key down below.
        if var lone = standaloneModifiers[hidCode] {
            lone.remove(owner)
            standaloneModifiers[hidCode] = lone.isEmpty ? nil : lone
        }
        if var repeaters = repeatOwners[hidCode] {
            repeaters.remove(owner)
            repeatOwners[hidCode] = repeaters.isEmpty ? nil : repeaters
            if repeaters.isEmpty { stopRepeat(hidCode) }
        }
        if var holders = keyHolders[hidCode] {
            holders.remove(owner)
            ownerScopes[hidCode]?[owner] = nil
            // Still held by another row: stays down, with that row's scope.
            if !holders.isEmpty {
                keyHolders[hidCode] = holders
                if let kept = holders.sorted().compactMap({ ownerScopes[hidCode]?[$0] }).first { keyScopes[hidCode] = kept }
                return
            }
            keyHolders.removeValue(forKey: hidCode)
            ownerScopes.removeValue(forKey: hidCode)
        }
        repeatOwners.removeValue(forKey: hidCode)
        stopRepeat(hidCode)
        pressedKeys.remove(hidCode)
        if (224...231).contains(hidCode) { mirrorOwnModifierBits() }
        let isModifier = modifierFlags(for: hidCode) != nil
        if isModifier { standaloneModifiers.removeValue(forKey: hidCode) }
        let scope = keyScopes.removeValue(forKey: hidCode)

        // Globe / fn is a pure modifier here. Posting a real fn key event would
        // trigger whatever single-press action the user has assigned to it, so
        // it only ever decorates the keys pressed alongside it.
        if hidCode == KeyCodeMap.globeFnCode { return }

        let posted = postedKeys.removeValue(forKey: hidCode)
        if let virtualCode = posted ?? virtualCode(for: hidCode, scope: scope) {
            if isModifier {
                // The release of a lone modifier: flagsChanged again, and the
                // flags are written even when empty. Left unset, the event
                // inherited the HID system state, where the key was still
                // down, so apps saw two presses and no release.
                lastOwnModifierChange[hidCode] = CFAbsoluteTimeGetCurrent()
                postModifierChange(virtualCode, down: false)
            } else {
                // Carry the modifiers of its own row that are still held, so
                // releasing the C of Command C does not read as a bare key-up.
                postPlainKey(virtualCode, down: false, modifiers: scopedModifierFlags(scope))
            }
        } else {
            postSpecialKey(hidCode, keyDown: false)
        }
    }

    /// The modifier flags a key carries: every held modifier that belongs to
    /// its own row (`scope`) or is held on its own. A nil scope takes every
    /// held modifier, the rule for callers that do not say which row pressed.
    private func scopedModifierFlags(_ scope: Set<Int>?, includingStandalone: Bool = true,
                                     physical: Bool = true) -> CGEventFlags {
        var flags: CGEventFlags = []
        if physical { flags = physicalKeyFlags(scope) }
        for code in pressedKeys {
            guard let f = modifierFlags(for: code) else { continue }
            if let scope, !scope.contains(code), standaloneModifiers[code] == nil { continue }
            // A modifier held on its own (a sprint row on Shift) stays off
            // the pointer's moves and the scroll wheel: Shift turned a
            // stick's scroll into a horizontal one.
            if !includingStandalone, standaloneModifiers[code] != nil { continue }
            flags.insert(f)
            // Which side, as a real keyboard's key events carry: apps that
            // tell Right Option from Left (iTerm2, VMs, remote desktops)
            // saw neither on the letter's own event.
            if let side = Self.deviceBit[code] { flags.insert(CGEventFlags(rawValue: side)) }
        }
        return flags
    }

    /// The physical keyboard's part of a key's flags. Main thread only.
    private func physicalKeyFlags(_ scope: Set<Int>?) -> CGEventFlags {
        var flags: CGEventFlags = []
        // A modifier the person is holding on the keyboard (not this app).
        // Shift goes on every key, as on a real keyboard: a one-handed user
        // holds Shift and presses a D-pad row for Down Arrow to extend a
        // selection. Command, Control and Option only reach a row that names
        // them (a Left Command row sending Command Tab lets the finger supply
        // the Command): one latched by Sticky Keys never clears for posted
        // keys, and went onto every controller key after it.
        // Never one this app holds for another row (pressedKeys), one it
        // moved itself in the last moment (the system's state can still show
        // the one it let go), or one the running preset reads as an input
        // (a Right Command row sending Delete is not Command Delete).
        let now = CFAbsoluteTimeGetCurrent()
        let physical = CGEventSource.flagsState(.hidSystemState).rawValue
        for (code, side) in Self.deviceBit where !pressedKeys.contains(code) && physical & side != 0 {
            let inScope = scope?.contains(code) == true
            guard now - (lastOwnModifierChange[code] ?? 0) > 0.3,
                  inScope || (Self.shiftCodes.contains(code) && !inputModifierCodes.contains(code)),
                  let f = modifierFlags(for: code) else { continue }
            flags.insert(f)
            flags.insert(CGEventFlags(rawValue: side))
        }
        // Caps Lock is on: letters from the controller type capitals too.
        if physical & CGEventFlags.maskAlphaShift.rawValue != 0 { flags.insert(.maskAlphaShift) }
        return flags
    }

    private var physicalButtonCheck = 0
    private var physicalLeftDown = false
    private var physicalRightDown = false

    /// When this app last pressed or let go of each modifier itself, by
    /// HID code.
    private var lastOwnModifierChange: [Int: CFAbsoluteTime] = [:]
    private static let shiftCodes: Set<Int> = [225, 229]
    /// Modifiers the running preset reads as its own inputs (a Mac key row
    /// on Right Command); set by the engine at start.
    var inputModifierCodes: Set<Int> = [] {
        didSet { refreshMouseFlagsCache() }
    }

    /// Tab and ` (Grave): the keys of the app and window switchers.
    private static let switcherKeys: Set<Int> = [43, 53]

    /// The NX_DEVICE bit of each side-specific modifier, by HID code.
    private static let deviceBit: [Int: UInt64] = [
        224: 0x0001, 228: 0x2000, 225: 0x0002, 229: 0x0004,
        226: 0x0020, 230: 0x0040, 227: 0x0008, 231: 0x0010,
    ]

    /// One ordinary key event with its flags written out in full.
    private func postPlainKey(_ virtualCode: Int, down: Bool, modifiers: CGEventFlags) {
        if virtualCode == kVK_CapsLock {
            if down { postCapsLockToggle() }
            return
        }
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(virtualCode), keyDown: down) else { return }
        // The bits CoreGraphics gave this key on its own (fn and numeric-pad
        // for the arrows and the keypad) are kept; every other bit is written
        // explicitly. An event whose flags are left unset inherits the HID
        // system state, which after a synthesized arrow still carries fn and
        // numeric-pad, so a Delete that followed an arrow became forward
        // delete and a Return became keypad Enter.
        var flags = modifiers
        flags.formUnion(keyOwnFlagBits(virtualCode))
        flags.insert(.maskNonCoalesced)
        event.flags = flags
        taggedPost(event)
        noteOwnPost(key: virtualCode, down: down)
    }

    /// A modifier going down or up. It goes out as flagsChanged, which is what
    /// a physical keyboard sends: posted as a keyDown it never reached apps
    /// that watch for a lone Option or Command tap (IME voice toggles,
    /// switchers). The flags are every modifier now held, with the device
    /// bit that tells left Option from right, so the event matches the
    /// physical key it stands for.
    private func postModifierChange(_ virtualCode: Int, down: Bool) {
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(virtualCode), keyDown: down) else { return }
        event.type = .flagsChanged
        var flags = flagsChangedModifierFlags()
        flags.insert(.maskNonCoalesced)
        event.flags = flags
        taggedPost(event)
        noteOwnPost(key: virtualCode, down: down)
        refreshMouseFlagsCache()
    }

    /// The flags a flagsChanged event carries: every modifier this app
    /// holds, with its side bit, plus the ones the person is holding on the
    /// keyboard and Caps Lock when it is on. Written with only this app's
    /// own, a lone Command tap while the person held Shift told every app
    /// that Shift had been let go.
    /// A physical modifier is read the way scopedModifierFlags reads it:
    /// never one this app holds itself (pressedKeys) or moved in the last
    /// moment, when the system's state can still show the one it let go.
    private func flagsChangedModifierFlags() -> CGEventFlags {
        var flags = currentModifierFlags()
        flags.formUnion(deviceModifierBits())
        let now = CFAbsoluteTimeGetCurrent()
        let physical = CGEventSource.flagsState(.hidSystemState).rawValue
        for (code, side) in Self.deviceBit where !pressedKeys.contains(code) && physical & side != 0 {
            guard now - (lastOwnModifierChange[code] ?? 0) > 0.3, let f = modifierFlags(for: code) else { continue }
            flags.insert(f)
            flags.insert(CGEventFlags(rawValue: side))
        }
        if physical & CGEventFlags.maskAlphaShift.rawValue != 0 { flags.insert(.maskAlphaShift) }
        return flags
    }

    /// Caps Lock. A plain keyDown and keyUp on its virtual key never toggles
    /// the lock: the key is a modifier to the system, and only a
    /// flagsChanged whose Caps Lock flag differs from the current state
    /// turns it on or off. One such event on the press, the lock read from
    /// the HID state first and flipped; the release posts nothing, and the
    /// own-posted record is left alone, so a releaseAll has nothing to let
    /// go of (there is no key to hold down).
    private func postCapsLockToggle() {
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(kVK_CapsLock), keyDown: true) else { return }
        event.type = .flagsChanged
        let on = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        var flags = flagsChangedModifierFlags()
        if on { flags.remove(.maskAlphaShift) } else { flags.insert(.maskAlphaShift) }
        flags.insert(.maskNonCoalesced)
        event.flags = flags
        taggedPost(event)
    }

    /// Type a literal string by posting keyboard events whose characters are
    /// set with keyboardSetUnicodeString, in 20-UTF-16-unit chunks (the API's
    /// per-event limit). Goes through the same taggedPost path as every other
    /// output, so the string cannot loop back as input and no new permission
    /// surface is involved. Capitals, symbols, and non-Latin text all work
    /// because the characters bypass keycode translation entirely.
    func typeString(_ text: String) {
        guard !text.isEmpty else { return }
        // Chunk on grapheme (Character) boundaries so a surrogate pair (emoji,
        // astral chars) or a combining sequence is never split across the
        // 20-UTF-16-unit API limit, which would corrupt the character.
        var chunk: [UInt16] = []
        // The text rides on key 0 (A) unless a row is holding A: its key-up
        // let go of the held A for the game. Then the first of a few rarely
        // bound keys that no row holds either, so a held F16 row is not let
        // go of the same way.
        let held = Set(postedKeys.values)
        let carrier: CGKeyCode = {
            if !held.contains(0) && !pressedKeys.contains(4) { return 0 }
            let spares = [kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20, kVK_F13, kVK_F14, kVK_F15]
            return CGKeyCode(spares.first { !held.contains($0) } ?? kVK_F16)
        }()
        func flush() {
            guard !chunk.isEmpty else { return }
            // Typed text carries no modifiers. Left unset, the flags came from
            // the HID system state, so text typed while a Command shortcut was
            // still held on another button went out as Command A, Select All.
            if let down = CGEvent(keyboardEventSource: eventSource, virtualKey: carrier, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                down.flags = [.maskNonCoalesced]
                taggedPost(down)
            }
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: carrier, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                up.flags = [.maskNonCoalesced]
                taggedPost(up)
            }
            chunk.removeAll(keepingCapacity: true)
        }
        for character in text {
            let u = Array(String(character).utf16)
            if !chunk.isEmpty && chunk.count + u.count > 20 { flush() }
            if u.count > 20 {
                // A single grapheme wider than the limit is pathological; post
                // it on its own rather than dropping or splitting it.
                flush()
                chunk = u
                flush()
                continue
            }
            chunk.append(contentsOf: u)
        }
        flush()
    }

    private func modifierFlags(for hidCode: Int) -> CGEventFlags? {
        switch hidCode {
        case 224, 228: return .maskControl
        case 225, 229: return .maskShift
        case 226, 230: return .maskAlternate
        case 227, 231: return .maskCommand
        case KeyCodeMap.globeFnCode: return .maskSecondaryFn
        default: return nil
        }
    }

    /// Union of the modifier flags for every modifier key currently held in
    /// `pressedKeys`. Applied to every synthesized key event so chords such as
    /// Cmd+C, Cmd+Shift+3, and Option+[ register with their modifiers instead
    /// of firing as bare keys.
    /// A source with no state of its own, used only to ask CoreGraphics which
    /// flag bits a key carries by itself (fn and numeric-pad for the arrows,
    /// fn for Home and End, numeric-pad for the keypad). Read off an event
    /// made with the real source, those bits are mixed with whatever the HID
    /// system state happens to hold, which is the pollution being avoided.
    private let probeSource = CGEventSource(stateID: .privateState)

    private func keyOwnFlagBits(_ virtualCode: Int) -> CGEventFlags {
        guard let e = CGEvent(keyboardEventSource: probeSource, virtualKey: CGKeyCode(virtualCode), keyDown: true) else { return [] }
        return e.flags.intersection([.maskSecondaryFn, .maskNumericPad])
    }

    /// The left/right device bits (the NX_DEVICE*KEYMASK values) for every
    /// modifier currently held, so a synthesized right Option carries the
    /// same bit a physical right Option does. Only flagsChanged events need
    /// them; ordinary key events carry the plain masks.
    private func deviceModifierBits() -> CGEventFlags {
        var bits: CGEventFlags = []
        for code in pressedKeys {
            switch code {
            case 224: bits.insert(CGEventFlags(rawValue: 0x0001))   // left control
            case 228: bits.insert(CGEventFlags(rawValue: 0x2000))   // right control
            case 225: bits.insert(CGEventFlags(rawValue: 0x0002))   // left shift
            case 229: bits.insert(CGEventFlags(rawValue: 0x0004))   // right shift
            case 226: bits.insert(CGEventFlags(rawValue: 0x0020))   // left option
            case 230: bits.insert(CGEventFlags(rawValue: 0x0040))   // right option
            case 227: bits.insert(CGEventFlags(rawValue: 0x0008))   // left command
            case 231: bits.insert(CGEventFlags(rawValue: 0x0010))   // right command
            default: break
            }
        }
        return bits
    }

    private func currentModifierFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        for code in pressedKeys {
            if let f = modifierFlags(for: code) { flags.insert(f) }
        }
        return flags
    }

    /// HID code → NSEvent.subtype:systemDefined NX key code. Static so
    /// it's allocated once at type init, not per call. Was previously
    /// a local `let` inside `postSpecialKey`, allocating a fresh dict
    /// on every media-key press.
    private static let specialKeyMap: [Int: Int] = [
        // NX_KEYTYPE values from IOKit's ev_keymap.h. Brightness was 0x91
        // and 0x90, which are not key types, so it did nothing.
        71: 3,      // Brightness Down (NX_KEYTYPE_BRIGHTNESS_DOWN)
        72: 2,      // Brightness Up (NX_KEYTYPE_BRIGHTNESS_UP)
        305: 22,    // Keyboard Light Down (NX_KEYTYPE_ILLUMINATION_DOWN)
        306: 21,    // Keyboard Light Up (NX_KEYTYPE_ILLUMINATION_UP)
        313: 14,    // Eject (NX_KEYTYPE_EJECT)
        307: 0x14,  // Rewind
        308: 0x10,  // Play/Pause
        309: 0x13,  // Fast Forward
        310: 0x07,  // Mute
        311: 0x00,  // Volume Up
        312: 0x01,  // Volume Down
    ]

    private func postSpecialKey(_ hidCode: Int, keyDown: Bool) {
        guard let nxKeyType = Self.specialKeyMap[hidCode] else { return }

        let flags: Int = keyDown ? 0xa00 : 0xb00
        let data1 = (nxKeyType << 16) | flags
        let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags)),
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: data1,
            data2: -1
        )
        if let cg = event?.cgEvent { taggedPost(cg) }
        noteOwnPost(specialKey: hidCode, down: keyDown)
    }

    // MARK: - Mouse Button Simulation

    /// The pointer's position in CoreGraphics' global space (origin at the
    /// top left of the primary display), the space every posted mouse event
    /// uses. Read from CoreGraphics rather than flipped from
    /// `NSEvent.mouseLocation`, so no screen height is involved (a second
    /// display of a different height once put the flip off and walked the
    /// pointer to the top edge), and it is safe on the motion pump's thread.
    private func pointerLocationCG() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// The display rectangles in the same space, from CoreGraphics, which is
    /// safe off the main thread. The pump used to ask NSScreen for them on
    /// its own queue on every move: AppKit does not promise that works off
    /// the main thread, an empty answer skipped the edge clamp entirely (a
    /// pointer that ran off the screen and would not come back), and the
    /// lookup at up to 125 Hz was CPU for nothing. Cached now, re-read when
    /// the arrangement changes and every two seconds, and never replaced by
    /// an empty list, so the clamp always has a screen to hold the pointer to.
    private let displayLock = NSLock()
    private var displayCache: [CGRect] = []
    private var displayCacheAt: TimeInterval = 0
    private var displaysChanged = true
    private var displayObserver: NSObjectProtocol?

    private func displayRectsCG() -> [CGRect] {
        displayLock.lock(); defer { displayLock.unlock() }
        if displayObserver == nil {
            displayObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.displayLock.lock()
                self.displaysChanged = true
                self.displayLock.unlock()
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if displaysChanged || displayCache.isEmpty || now - displayCacheAt > 2 {
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success, count > 0 {
                displayCache = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
                displaysChanged = false
            }
            displayCacheAt = now
        }
        return displayCache
    }

    /// `point` if some display contains it; otherwise the point pulled back
    /// onto the edge of the display that held `previous` (or the nearest).
    private func clampedToDisplays(_ point: CGPoint, from previous: CGPoint) -> CGPoint {
        var rects = displayRectsCG()
        if rects.isEmpty {
            // No list yet (the very first read failed): hold the pointer to
            // the main display rather than letting it run off every screen,
            // where it turns invisible until the real mouse is moved.
            let main = CGDisplayBounds(CGMainDisplayID())
            if main.width > 1, main.height > 1 { rects = [main] }
        }
        guard !rects.isEmpty else { return point }
        if rects.contains(where: { $0.contains(point) }) { return point }
        let home = rects.first(where: { $0.contains(previous) }) ?? rects.min(by: {
            hypot($0.midX - point.x, $0.midY - point.y) < hypot($1.midX - point.x, $1.midY - point.y)
        })!
        return CGPoint(x: min(max(point.x, home.minX), home.maxX - 1),
                       y: min(max(point.y, home.minY), home.maxY - 1))
    }

    /// Put the pointer at a fixed screen point (CoreGraphics coordinates,
    /// origin top-left) before a click, for auto-click rows parked on a
    /// button on screen. Posts a real move event so the app under the
    /// pointer sees the pointer arrive, then warps so the click lands there.
    /// The pointer goes to a point in a straight line over `seconds` (a
    /// macro's Move pointer step), or at once when the time is 0. Called
    /// off the main thread by the macro chain; the sleep ends early when
    /// the row is canceled.
    func glidePointer(toX x: Double, y: Double, seconds: Double, row: String, generation: Int) {
        let steps = seconds > 0 ? max(1, Int(min(seconds, 30) * 120)) : 1
        if steps <= 1 { placePointer(atX: x, y: y); return }
        let from = pointerLocationCG()
        for i in 1...steps {
            // A chain the engine ended (stop, a pause edge, a lock) stops
            // moving the pointer at once.
            if MacroCancelFlags.shared.isCanceled(row, generation: generation) { return }
            let t = Double(i) / Double(steps)
            placePointer(atX: Double(from.x) + (x - Double(from.x)) * t, y: Double(from.y) + (y - Double(from.y)) * t)
            if i < steps { MacroCancelFlags.shared.sleep(seconds / Double(steps), row: row, generation: generation) }
        }
    }

    func placePointer(atX x: Double, y: Double) {
        let point = CGPoint(x: x, y: y)
        // The arrival is a drag while a button is held, as a move is in
        // moveMouse: a plain move with the button down read as the drag
        // ending, so a drag parked on a fixed point let go halfway.
        // Decided and posted under the lock, as moveMouse does: a glide on
        // the macro thread while main posted a click went out as a move
        // after the button went down, or as a drag after it came up.
        let leftDown = Self.hardwareButtonDown(.left), rightDown = Self.hardwareButtonDown(.right)
        mouseLock.lock()
        let held = pressedMouseButtons
        let type: CGEventType
        let button: CGMouseButton
        var otherNumber: Int?
        if held.contains(0) { type = .leftMouseDragged; button = .left }
        else if held.contains(1) { type = .rightMouseDragged; button = .right }
        else if let other = held.first { type = .otherMouseDragged; button = .center; otherNumber = other }
        else if leftDown { type = .leftMouseDragged; button = .left }
        else if rightDown { type = .rightMouseDragged; button = .right }
        else { type = .mouseMoved; button = .left }
        if let move = CGEvent(mouseEventSource: eventSource, mouseType: type,
                              mouseCursorPosition: point, mouseButton: button) {
            if let n = otherNumber { move.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n)) }
            move.flags = cachedMouseEventFlagsLocked(includingStandalone: type != .mouseMoved)
            taggedPost(move)
        }
        mouseLock.unlock()
        #if DEBUG
        if TestCapture.active { TestCapture.note("place \(Int(x)),\(Int(y))"); return }
        #endif
        CGWarpMouseCursorPosition(point)
        // Re-associated, as in warpPointer: a bare warp froze the physical
        // mouse for a quarter second on every fixed-point auto-click pulse.
        CGAssociateMouseAndMouseCursorPosition(1)
        // Under the lock the motion pump reads it with, and stamped, so the
        // pump continues from here instead of re-reading a stale position.
        mouseLock.lock()
        trackedCursor = point
        trackedAt = ProcessInfo.processInfo.systemUptime
        mouseLock.unlock()
    }

    /// The mouse's own button, read from the hardware state.
    private static func hardwareButtonDown(_ button: CGMouseButton) -> Bool {
        #if DEBUG
        if let fake = debugHardwareButtonsDown { return fake }
        #endif
        return CGEventSource.buttonState(.hidSystemState, button: button)
    }

    /// Where this app last put the pointer and when (a stick or gyro move, a
    /// warp, a confine), for the pointer speed shaper to start from there.
    func lastPlacedPointer() -> (point: CGPoint?, at: TimeInterval) {
        mouseLock.lock(); defer { mouseLock.unlock() }
        return (trackedCursor, trackedAt)
    }

    /// Put the pointer somewhere without a move event (confine, recenter).
    /// Through here rather than a bare CGWarpMouseCursorPosition: the pump's
    /// next stick or gyro move carried on from the old tracked point and
    /// undid the warp, and a warp freezes the physical mouse for about a
    /// quarter second unless the mouse is re-associated with the cursor.
    func warpPointer(to point: CGPoint) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("warp \(Int(point.x)),\(Int(point.y))"); return }
        #endif
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
        mouseLock.lock()
        trackedCursor = point
        trackedAt = ProcessInfo.processInfo.systemUptime
        mouseLock.unlock()
    }

    /// Move the pointer to the center of whichever screen it is on, for the
    /// Center Pointer app action and every motion re-zero. Returns where it
    /// put the pointer, or nil when no display is known.
    @discardableResult
    func centerPointerOnCurrentScreen() -> CGPoint? {
        guard let center = Self.recenterPoint(pointer: pointerLocationCG(), displays: displayRectsCG()) else {
            return nil
        }
        placePointer(atX: Double(center.x), y: Double(center.y))
        return center
    }

    /// The center of the display that holds `pointer`. Both are in
    /// CoreGraphics' global space (origin at the top left of the primary
    /// display, y growing down, as `CGDisplayBounds` and `CGEvent.location`
    /// report it), so no AppKit flip is involved. A pointer on a display's
    /// bottom or right edge, which `CGRect.contains` leaves out, or one just
    /// off every display, belongs to the nearest display, never to the
    /// first one in the list: falling back to the first sent the re-center
    /// to the primary monitor from a pointer on a second one.
    nonisolated static func recenterPoint(pointer: CGPoint, displays: [CGRect]) -> CGPoint? {
        let usable = displays.filter { $0.width > 1 && $0.height > 1 }
        guard !usable.isEmpty else { return nil }
        func distance(_ r: CGRect) -> CGFloat {
            let dx = max(r.minX - pointer.x, 0, pointer.x - r.maxX)
            let dy = max(r.minY - pointer.y, 0, pointer.y - r.maxY)
            return hypot(dx, dy)
        }
        let screen = usable.first(where: { $0.contains(pointer) })
            ?? usable.min(by: { distance($0) < distance($1) })!
        // Whole points, so the pointer lands on the same spot every time.
        return CGPoint(x: (screen.midX).rounded(.down), y: (screen.midY).rounded(.down))
    }

    /// Buttons this simulator can post: 0 left, 1 right, 2 middle, 3 to
    /// 31 the extra buttons a gaming mouse has. Anything else, including a
    /// negative index from a hand-edited preset, is refused up front rather
    /// than converted, since `UInt32(-1)` traps.
    private static func isPostableMouseButton(_ index: Int) -> Bool {
        (0...31).contains(index)
    }

    /// Click counting. Posted mouse events carry a click count of 1 unless it
    /// is set, and apps read double and triple clicks from that count
    /// (NSEvent.clickCount), not from the timing, so two quick synthesized
    /// clicks reached them as two single clicks: a Double click row, or two
    /// quick presses of a Click button, did not open a file in Finder.
    private var lastClickButton = -1
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint = CGPoint.zero
    private var lastClickCount = 0
    /// The count each held button was pressed with, for its release and drags.
    private var pressedClickCounts: [Int: Int] = [:]

    /// `singleClick`: a turbo or auto-click pulse. Each is its own click,
    /// never part of a double click, or an auto-clicker at 10 a second sent
    /// click 2, 3, 4 and up and opened files and selected words.
    func mouseButtonDown(_ button: Int, owner: String = "", singleClick: Bool = false) {
        // Every early return must release the lock. An earlier version
        // returned with it held for any button past 2 (or with no screen
        // during sleep), which hung the pointer pump and then every later
        // press, and left the emergency stop unable to run.
        guard Self.isPostableMouseButton(button) else { return }
        // CoreGraphics answers even during sleep and wake, so the press
        // always reaches the front app and matches the release that follows.
        let point = pointerLocationCG()
        let now = ProcessInfo.processInfo.systemUptime
        let interval = NSEvent.doubleClickInterval
        mouseLock.lock()
        mouseHolders[button, default: []].insert(owner)
        let alreadyDown = pressedMouseButtons.contains(button)
        var count = 1
        if !alreadyDown {
            pressedMouseButtons.insert(button)
            // The next click of a double or triple click: same button, soon
            // enough for the system's double-click speed, about the same spot.
            // A triple click is the most any app reads; a fourth starts over.
            if !singleClick, button == lastClickButton, now - lastClickTime <= interval,
               abs(point.x - lastClickPoint.x) <= 4, abs(point.y - lastClickPoint.y) <= 4 {
                count = lastClickCount >= 3 ? 1 : lastClickCount + 1
            }
            lastClickButton = button
            // A turbo or auto-click pulse never starts a chain either, or the
            // next ordinary click at that spot went out as a double click.
            lastClickTime = singleClick ? 0 : now
            lastClickPoint = point
            lastClickCount = count
            pressedClickCounts[button] = count
            // Posted under the lock, as the pump's moves are: let go of
            // first, the pump slipped a drag in between the set and the
            // press, so an app saw a drag start before its mouse-down.
            // postMouseButton blocks on nothing and takes only the
            // own-posted lock, which nothing holds while asking for this one.
            postMouseButton(button, down: true, at: point, clickCount: count)
        }
        mouseLock.unlock()
    }

    func mouseButtonUp(_ button: Int, owner: String = "") {
        guard Self.isPostableMouseButton(button) else { return }
        // Read before the lock, as mouseButtonDown does: a window server
        // round trip under it held up the pump and the glide.
        let here = pointerLocationCG()
        mouseLock.lock()
        if var holders = mouseHolders[button], pressedMouseButtons.contains(button) {
            holders.remove(owner)
            // Still held by another row, for example the other half of a drag.
            if !holders.isEmpty { mouseHolders[button] = holders; mouseLock.unlock(); return }
        }
        mouseHolders.removeValue(forKey: button)
        let wasDown = pressedMouseButtons.remove(button) != nil
        let count = pressedClickCounts.removeValue(forKey: button) ?? 1
        // Always release, even with no screen, so a button never stays
        // physically down past a sleep. Under the lock, so the pump cannot
        // post a drag for a button already dropped from the set.
        if wasDown {
            postMouseButton(button, down: false, at: here, clickCount: count)
        }
        mouseLock.unlock()
    }

    /// One button event. Left and right have their own event types; every
    /// other button is an "other" event carrying its number in the
    /// button-number field, which is how CoreGraphics addresses the extra
    /// buttons on a gaming mouse. Only 0, 1 and 2 exist as CGMouseButton
    /// values, so the old code could not represent button 3 at all.
    private func postMouseButton(_ button: Int, down: Bool, at point: CGPoint, clickCount: Int) {
        let type: CGEventType
        let cgButton: CGMouseButton
        switch button {
        case 0: type = down ? .leftMouseDown : .leftMouseUp;   cgButton = .left
        case 1: type = down ? .rightMouseDown : .rightMouseUp; cgButton = .right
        default: type = down ? .otherMouseDown : .otherMouseUp; cgButton = .center
        }
        guard let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: cgButton) else { return }
        if button >= 2 {
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        // A click keeps every modifier this app holds, a lone one too: a
        // Command click row holds its Command on its own (its chord is the
        // modifier alone), and so does the Option of an Option drag.
        event.flags = cachedMouseEventFlagsLocked(includingStandalone: true)
        taggedPost(event)
        noteOwnPost(button: button, down: down)
    }

    /// The flags a mouse or scroll event carries, written out so the event
    /// does not inherit every bit the HID state holds: this app's own
    /// modifiers (the lone-held ones left off when asked), Caps Lock, and
    /// every modifier the person holds on the keyboard, Command, Option and
    /// Control included, as 1.8's unset flags gave them: a Command click
    /// adds to a selection, a Control click opens a menu. Only this app's
    /// part is cached; the keyboard's is read live from the system with the
    /// cached gate, so the pump and the macro thread see a Shift pressed or
    /// let go since the last key event.
    private var cachedMouseFlags: (all: CGEventFlags, noStandalone: CGEventFlags) = ([], [])

    /// The physical modifiers a mouse event may not take: held by this app
    /// (its own part covers them) or read by the preset as an input, with
    /// when this app last moved each one. Read and written under mouseLock.
    private var cachedPhysicalGate: (skip: Set<Int>, ownChange: [Int: CFAbsoluteTime]) = ([], [:])

    /// Recompute this app's part and the gate. Main thread only, like the
    /// sets it reads.
    private func refreshMouseFlagsCache() {
        let all = scopedModifierFlags(nil, includingStandalone: true, physical: false)
        let noStandalone = scopedModifierFlags(nil, includingStandalone: false, physical: false)
        let gate = (skip: pressedKeys.union(inputModifierCodes), ownChange: lastOwnModifierChange)
        mouseLock.lock()
        cachedMouseFlags = (all, noStandalone)
        cachedPhysicalGate = gate
        mouseLock.unlock()
    }

    /// The flags, for callers that already hold mouseLock. Any thread.
    private func cachedMouseEventFlagsLocked(includingStandalone: Bool) -> CGEventFlags {
        var flags = includingStandalone ? cachedMouseFlags.all : cachedMouseFlags.noStandalone
        let now = CFAbsoluteTimeGetCurrent()
        #if DEBUG
        let physical = Self.debugPhysicalFlags ?? CGEventSource.flagsState(.hidSystemState).rawValue
        #else
        let physical = CGEventSource.flagsState(.hidSystemState).rawValue
        #endif
        for (code, side) in Self.deviceBit where physical & side != 0 && !cachedPhysicalGate.skip.contains(code) {
            guard now - (cachedPhysicalGate.ownChange[code] ?? 0) > 0.3, let f = modifierFlags(for: code) else { continue }
            flags.insert(f)
            flags.insert(CGEventFlags(rawValue: side))
        }
        if physical & CGEventFlags.maskAlphaShift.rawValue != 0 { flags.insert(.maskAlphaShift) }
        return flags
    }

    /// The cached flags, from any thread.
    private func cachedMouseEventFlags(includingStandalone: Bool) -> CGEventFlags {
        mouseLock.lock(); defer { mouseLock.unlock() }
        return cachedMouseEventFlagsLocked(includingStandalone: includingStandalone)
    }

    // MARK: - Mouse Motion Simulation

    /// Cursor position we last posted, so continuous motion does not ask the
    /// window server where the cursor is on every poll frame (that call plus
    /// the screen lookup was the cost behind "Variable Sensitivity spikes
    /// the CPU"). Re-read from the system after an idle gap, when the user
    /// may have moved the real mouse, and every 16th move so the tracked
    /// point cannot drift from the real one for long.
    private var trackedCursor: CGPoint?
    private var trackedAt: TimeInterval = 0
    private var trackedFrames = 0
    /// Guards the tracked-cursor state and the pressed-button set, which the
    /// motion pump reads from its own thread while the main thread presses
    /// and releases buttons.
    private let mouseLock = NSLock()

    /// True while a row holds a synthesized mouse button, so the editor's
    /// live reload waits instead of letting go of a drag halfway.
    var holdsMouseButton: Bool {
        mouseLock.lock(); defer { mouseLock.unlock() }
        return !pressedMouseButtons.isEmpty
    }

    // MARK: Precision, saved spots, next screen

    private let precisionLock = NSLock()
    /// Precision While Held: the share of normal speed each holding row
    /// asks for. The smallest wins; empty means full speed.
    private var precisionHolders: [String: Double] = [:]
    private var precisionCarry: (x: Double, y: Double) = (0, 0)
    /// Save Pointer Spot's spots 1 to 3, in CoreGraphics space.
    private var savedSpots: [Int: CGPoint] = [:]

    func setPrecision(_ share: Double?, owner: String) {
        precisionLock.lock(); defer { precisionLock.unlock() }
        if let share { precisionHolders[owner] = share } else { precisionHolders[owner] = nil }
        if precisionHolders.isEmpty { precisionCarry = (0, 0) }
    }

    func clearPrecision() {
        precisionLock.lock(); defer { precisionLock.unlock() }
        precisionHolders.removeAll()
        precisionCarry = (0, 0)
    }

    #if DEBUG
    var debugPrecisionHolders: Int {
        precisionLock.lock(); defer { precisionLock.unlock() }
        return precisionHolders.count
    }
    #endif

    /// The holds of one controller group's rows, for a pad that left.
    func clearPrecision(ownerPrefix prefix: String) {
        precisionLock.lock(); defer { precisionLock.unlock() }
        precisionHolders = precisionHolders.filter { !$0.key.hasPrefix(prefix) }
        if precisionHolders.isEmpty { precisionCarry = (0, 0) }
    }

    /// moveMouse for continuous pointer motion (sticks, gyro, touchpads,
    /// Mouse Motion rows), slowed while Precision While Held is held. The
    /// fraction a slow frame leaves is carried, so slow motion still moves.
    func moveMouseScaled(deltaX: Int, deltaY: Int) {
        precisionLock.lock()
        guard let share = precisionHolders.values.min() else {
            precisionLock.unlock()
            moveMouse(deltaX: deltaX, deltaY: deltaY)
            return
        }
        let x = Double(deltaX) * share + precisionCarry.x
        let y = Double(deltaY) * share + precisionCarry.y
        let wx = Int(x), wy = Int(y)
        precisionCarry = (x - Double(wx), y - Double(wy))
        precisionLock.unlock()
        if wx != 0 || wy != 0 { moveMouse(deltaX: wx, deltaY: wy) }
    }

    func savePointerSpot(_ spot: Int) {
        let here = pointerLocationCG()
        precisionLock.lock(); savedSpots[spot] = here; precisionLock.unlock()
    }

    #if DEBUG
    /// Tests only: a saved spot as it is, and put back as it was.
    var debugSavedSpots: [Int: CGPoint] {
        get { precisionLock.lock(); defer { precisionLock.unlock() }; return savedSpots }
        set { precisionLock.lock(); savedSpots = newValue; precisionLock.unlock() }
    }
    #endif

    /// Back to a saved spot, returning it; nil when that spot was never
    /// saved or is on no display now.
    @discardableResult
    func returnToPointerSpot(_ spot: Int) -> CGPoint? {
        precisionLock.lock(); let point = savedSpots[spot]; precisionLock.unlock()
        guard let point, displayRectsCG().contains(where: { $0.insetBy(dx: -1, dy: -1).contains(point) }) else { return nil }
        placePointer(atX: Double(point.x), y: Double(point.y))
        return point
    }

    /// The pointer to the middle of the next display, left to right, round
    /// to the first after the last. Nil with a single display.
    @discardableResult
    func pointerToNextScreen() -> CGPoint? {
        let displays = displayRectsCG().sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }
        guard displays.count > 1 else { return nil }
        let here = pointerLocationCG()
        let current = displays.firstIndex { $0.insetBy(dx: -1, dy: -1).contains(here) } ?? 0
        let next = displays[(current + 1) % displays.count]
        placePointer(atX: Double(next.midX), y: Double(next.midY))
        return CGPoint(x: next.midX, y: next.midY)
    }

    func moveMouse(deltaX: Int, deltaY: Int) {
        mouseLock.lock(); defer { mouseLock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        trackedFrames &+= 1
        if trackedCursor == nil || now - trackedAt > 0.1 {
            trackedCursor = pointerLocationCG()
        } else if trackedFrames % 16 == 0, let tracked = trackedCursor {
            // Periodic check against the real pointer. Adopt it only when it
            // has clearly moved on its own (the user touched the mouse, or a
            // screen edge stopped us); a difference of a pixel or two is
            // just the window server not having applied the last events yet,
            // and snapping to it every eighth frame put a visible hitch in
            // otherwise smooth motion.
            let real = pointerLocationCG()
            // The window server applies posted moves a little behind the
            // pump's 240 Hz, so the real pointer can trail by a few steps
            // without anything being wrong; only a clearly larger gap means
            // the pointer was moved by something else or stopped at an edge.
            if abs(real.x - tracked.x) > 64 || abs(real.y - tracked.y) > 64 {
                trackedCursor = real
            }
        }
        trackedAt = now
        var point = trackedCursor ?? .zero
        point.x += CGFloat(deltaX)
        point.y += CGFloat(deltaY)
        // Keep the tracked point on a display. Without this it runs on past
        // the edge while the real pointer sits at it, and the eventual resync
        // makes the pointer bounce back in from the edge.
        point = clampedToDisplays(point, from: trackedCursor ?? point)
        trackedCursor = point

        // A move while a mapped button is held must be a drag event, or
        // window moves, text selection, sliders and drag-and-drop never
        // happen: the system does not promote a plain move into a drag.
        let type: CGEventType
        let button: CGMouseButton
        var otherNumber: Int?
        var heldButton: Int?
        if pressedMouseButtons.contains(0) {
            type = .leftMouseDragged; button = .left; heldButton = 0
        } else if pressedMouseButtons.contains(1) {
            type = .rightMouseDragged; button = .right; heldButton = 1
        } else if let other = pressedMouseButtons.first {
            type = .otherMouseDragged; button = .center; otherNumber = other; heldButton = other
        } else {
            // A button held on the real trackpad or mouse drags too: someone
            // who holds the click with one finger and steers with a stick.
            // Read every eighth move, so the 240 Hz path stays cheap.
            // While either reads held it is checked every move, so a
            // release is seen at once and never leaves stale drags behind.
            physicalButtonCheck &+= 1
            if physicalButtonCheck % 8 == 1 || physicalLeftDown || physicalRightDown {
                physicalLeftDown = CGEventSource.buttonState(.hidSystemState, button: .left)
                physicalRightDown = CGEventSource.buttonState(.hidSystemState, button: .right)
            }
            if physicalLeftDown { type = .leftMouseDragged; button = .left }
            else if physicalRightDown { type = .rightMouseDragged; button = .right }
            else { type = .mouseMoved; button = .left }
        }

        if let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                               mouseCursorPosition: point, mouseButton: button) {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(deltaX))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(deltaY))
            if let n = otherNumber { event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n)) }
            // A drag carries the count of the press that started it, so a
            // double click held and dragged selects word by word, as with a mouse.
            if let held = heldButton, let n = pressedClickCounts[held] {
                event.setIntegerValueField(.mouseEventClickState, value: Int64(n))
            }
            // A drag keeps the modifiers of the press that started it (an
            // Option drag copies); a plain move leaves the lone-held ones off.
            // From the cache: the pump calls this off the main thread.
            event.flags = cachedMouseEventFlagsLocked(includingStandalone: type != .mouseMoved)
            taggedPost(event)
        }
    }

    // MARK: - Mouse Wheel Simulation

    func scrollWheel(deltaX: Int32, deltaY: Int32) {
        scrollLock.lock()
        let dx = scrollReverseHorizontal ? 0 &- deltaX : deltaX
        let dy = scrollReverseVertical ? 0 &- deltaY : deltaY
        if scrollGlide != nil {
            glideOwed.x += Double(dx)
            glideOwed.y += Double(dy)
            scrollLock.unlock()
            startGlide()
            return
        }
        scrollLock.unlock()
        postPixelScroll(deltaX: dx, deltaY: dy)
    }

    /// The pump's own stick or dial scroll, from its tick. With Smooth
    /// scrolling on, the pump steps the glide itself (glideStep, called next
    /// in the same tick, so the first share goes out as the scroll arrives)
    /// and true comes back; a glide the private timer was stepping is taken
    /// over, so a scrolling stick never keeps two 125 Hz timers going.
    func scrollWheelFromPump(deltaX: Int32, deltaY: Int32) -> Bool {
        scrollLock.lock()
        let dx = scrollReverseHorizontal ? 0 &- deltaX : deltaX
        let dy = scrollReverseVertical ? 0 &- deltaY : deltaY
        if scrollGlide != nil {
            glideOwed.x += Double(dx)
            glideOwed.y += Double(dy)
            switch glideDriver {
            case .none:
                glideDriver = .pump
                glideLastTick = CACurrentMediaTime()
            case .timer:
                // glideLastTick carries on: the next step measures from the
                // timer's last one, as the timer's own next tick would have.
                glideTimer?.cancel(); glideTimer = nil
                glideDriver = .pump
            case .pump:
                break
            }
            scrollLock.unlock()
            return true
        }
        scrollLock.unlock()
        postPixelScroll(deltaX: dx, deltaY: dy)
        return false
    }

    /// A pixel scroll as it goes out: to the Test Bench's catcher or posted.
    /// Not private: the pump posts its glide steps through it.
    func postPixelScroll(deltaX: Int32, deltaY: Int32) {
        if let sink = scrollSink() { sink(deltaX, deltaY, false); return }
        if let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .pixel,
                               wheelCount: 2, wheel1: deltaY, wheel2: deltaX, wheel3: 0) {
            // A modifier a row holds on its own rides on the scroll, as one
            // held on the keyboard does: a button on Option and a stick on
            // the wheel zoom an editing app's timeline together, and a
            // button on Shift turns the scroll sideways. Set here and not
            // left to the HID state, so a modifier the preset reads as an
            // input stays off.
            // From the cache: the pump calls this off the main thread.
            event.flags = cachedMouseEventFlags(includingStandalone: true)
            taggedPost(event)
        }
    }

    /// One wheel notch, posted in line units like a real notched wheel.
    /// A 5-pixel scroll read back as continuous (trackpad-style) scrolling,
    /// which games that count notches, such as weapon switching, ignore.
    /// Same sign as before, so presets keep their direction.
    /// One wheel notch, a line each, so games that count notches see them.
    /// `lines` carries the preset's Scroll speed, which these rows ignored.
    func scrollWheelStep(axis: MouseAxis, direction: MouseDirection, lines: Int = 1) {
        let count = Int32(max(1, min(20, lines)))
        let vertical = axis == .vertical
        // With a modifier down (held on its own by a row, in a chord, or on
        // the keyboard) the notch stays a line event, so Command then
        // Scroll up zooms: the wheel shaper keeps the real wheel's notch
        // the same way, and a glide's pixel scrolls read as a trackpad.
        let modified = !cachedMouseEventFlags(includingStandalone: true)
            .intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
        scrollLock.lock()
        let reversed = vertical ? scrollReverseVertical : scrollReverseHorizontal
        let delta: Int32 = (direction == .positive) != reversed ? count : -count
        // Smooth scrolling glides the notch out in pixels. Games that count
        // notches see none, which the utility's description says.
        if scrollGlide != nil, !modified {
            let pixels = Double(delta) * Self.glidePixelsPerLine
            if vertical { glideOwed.y += pixels } else { glideOwed.x += pixels }
            scrollLock.unlock()
            startGlide()
            return
        }
        scrollLock.unlock()
        if let sink = scrollSink() { sink(vertical ? 0 : delta, vertical ? delta : 0, true); return }
        if let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .line,
                               wheelCount: 2, wheel1: vertical ? delta : 0,
                               wheel2: vertical ? 0 : delta, wheel3: 0) {
            // A notch keeps a modifier held on its own, as a pixel scroll
            // does: Command then Scroll up zooms.
            event.flags = cachedMouseEventFlags(includingStandalone: true)
            taggedPost(event)
        }
    }

    // MARK: - Scroll direction and smooth scrolling

    /// The running preset's Scroll direction and Smooth scrolling, applied
    /// to every scroll this app posts. Set by MappingEngine when the
    /// running preset changes; off when nothing runs.
    private let scrollLock = NSLock()
    private var scrollReverseVertical = false
    private var scrollReverseHorizontal = false
    /// The glide's time constant in seconds; nil posts each scroll at once.
    private var scrollGlide: Double?
    /// Pixels still to scroll, handed out a share per tick.
    private var glideOwed: (x: Double, y: Double) = (0, 0)
    /// Who steps the glide: nobody, its own timer (the fallback, while the
    /// pump is not running), or the pump's tick. One at a time, so a share
    /// is never taken twice in a frame. Under scrollLock, as all glide state.
    private enum GlideDriver { case none, timer, pump }
    private var glideDriver: GlideDriver = .none
    private var glideTimer: DispatchSourceTimer?
    /// Which timer is current: a canceled one's tick already queued does nothing.
    private var glideTimerSerial: UInt64 = 0
    private var glideLastTick: CFTimeInterval = 0
    private let glideQueue = DispatchQueue(label: "InputConfig.SmoothScroll", qos: .userInteractive)
    /// One wheel notch's distance when it glides.
    private static let glidePixelsPerLine: Double = 40

    /// The Test Bench's catcher: scrolls go to it (x, y, in lines) instead
    /// of the system, so a check never scrolls the app in front.
    private var testScrollSink: ((Int32, Int32, Bool) -> Void)?
    func setTestScrollSink(_ sink: ((Int32, Int32, Bool) -> Void)?) {
        scrollLock.lock(); testScrollSink = sink; scrollLock.unlock()
    }
    private func scrollSink() -> ((Int32, Int32, Bool) -> Void)? {
        scrollLock.lock(); defer { scrollLock.unlock() }
        return testScrollSink
    }

    /// `glideMs` is how long a scroll takes to settle; nil turns it off.
    func setScrollStyle(reverseVertical: Bool, reverseHorizontal: Bool, glideMs: Double?) {
        scrollLock.lock()
        scrollReverseVertical = reverseVertical
        scrollReverseHorizontal = reverseHorizontal
        // About 95% of the distance is covered in three time constants.
        scrollGlide = glideMs.map { max(0.01, $0 / 3000) }
        if scrollGlide == nil { glideOwed = (0, 0) }
        scrollLock.unlock()
    }

    /// Sets a glide going. While the pump runs, its tick steps the glide
    /// (glideStep), woken for it at once, so the glide does not keep a
    /// second 125 Hz timer beside the pump's. Otherwise the glide's own
    /// timer steps it, as before: the wheel shaper and scrollWheelStep
    /// glide with no pointer preset running, and so no pump.
    private func startGlide() {
        scrollLock.lock()
        guard glideDriver == .none else { scrollLock.unlock(); return }
        // Claimed for the pump before asking it, so a tick that comes at
        // once finds it; handed to the timer below when the pump is off.
        glideDriver = .pump
        glideLastTick = CACurrentMediaTime()
        scrollLock.unlock()
        // Never with scrollLock held: the pump's lock is never taken inside it.
        if MouseMotionPump.shared.wakeForGlide() { return }
        scrollLock.lock()
        // Still ours: a pump that stopped meanwhile may have started the
        // timer already (glidePumpStopped), or a late tick finished it.
        if glideDriver == .pump { startGlideTimerLocked(firstIn: .now()) }
        scrollLock.unlock()
    }

    /// The glide's own timer, with scrollLock held.
    private func startGlideTimerLocked(firstIn deadline: DispatchTime) {
        glideTimer?.cancel()
        glideTimerSerial &+= 1
        let serial = glideTimerSerial
        let timer = DispatchSource.makeTimerSource(queue: glideQueue)
        timer.schedule(deadline: deadline, repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.glideTick(serial: serial) }
        glideTimer = timer
        glideDriver = .timer
        timer.resume()
    }

    /// The glide's own timer: posts a share of what is owed, more while a
    /// lot is owed and less as it settles, so a scroll eases out instead of
    /// jumping.
    private func glideTick(serial: UInt64) {
        let now = CACurrentMediaTime()
        scrollLock.lock()
        // Taken over by the pump, or replaced: this timer is done.
        guard glideDriver == .timer, serial == glideTimerSerial else { scrollLock.unlock(); return }
        let step = glideShareLocked(now: now)
        if !step.owedLeft {
            glideTimer?.cancel(); glideTimer = nil
            glideDriver = .none
        }
        scrollLock.unlock()
        if step.x != 0 || step.y != 0 { postPixelScroll(deltaX: step.x, deltaY: step.y) }
    }

    /// One step of a glide the pump is stepping, from the pump's tick and
    /// outside its lock. The caller posts x and y (postPixelScroll). When
    /// owedLeft is false the glide is over (or is not the pump's) and the
    /// pump may sleep again.
    func glideStep(now: CFTimeInterval) -> (x: Int32, y: Int32, owedLeft: Bool) {
        scrollLock.lock(); defer { scrollLock.unlock() }
        guard glideDriver == .pump else { return (0, 0, false) }
        let step = glideShareLocked(now: now)
        if !step.owedLeft { glideDriver = .none }
        return step
    }

    /// The pump stopped (a preset stopped, the watchdog): a glide it was
    /// stepping goes on on the glide's own timer from the next frame, as a
    /// glide always did once started. The watchdog then drops what is owed
    /// (forgetHeldPointerState), and the timer's next tick finds nothing.
    /// Never called with the pump's lock held.
    func glidePumpStopped() {
        scrollLock.lock(); defer { scrollLock.unlock() }
        guard glideDriver == .pump else { return }
        if abs(glideOwed.x) < 1 && abs(glideOwed.y) < 1 {
            glideOwed = (0, 0)
            glideDriver = .none
        } else {
            startGlideTimerLocked(firstIn: .now() + .milliseconds(8))
        }
    }

    #if DEBUG
    /// Tests only: every glide step takes this time step instead of the
    /// time measured, so a glide's steps are the same whoever ticks it.
    nonisolated(unsafe) static var debugGlideStepSeconds: Double?
    #endif

    /// A share of what is owed, with scrollLock held. The same for the
    /// timer and the pump. owedLeft false: nothing was left to send, what is
    /// owed is cleared, and the glide is over.
    private func glideShareLocked(now: CFTimeInterval) -> (x: Int32, y: Int32, owedLeft: Bool) {
        // At least one frame's share: the first tick fires as the scroll
        // arrives, with no time gone, and sent a single pixel.
        let measured = min(0.05, max(1.0 / 120, now - glideLastTick))
        #if DEBUG
        let dt = Self.debugGlideStepSeconds ?? measured
        #else
        let dt = measured
        #endif
        glideLastTick = now
        guard let tau = scrollGlide else {
            glideOwed = (0, 0)
            return (0, 0, false)
        }
        let share = 1 - exp(-dt / tau)
        func take(_ owed: inout Double) -> Int32 {
            guard abs(owed) >= 1 else { return 0 }
            // At least a pixel a tick, so the end of a glide does not crawl.
            let step = owed * share
            let whole = abs(step) < 1 ? (owed > 0 ? 1 : -1) : step.rounded(.towardZero)
            let clamped = max(-4096, min(4096, whole))
            owed -= clamped
            return Int32(clamped)
        }
        let x = take(&glideOwed.x)
        let y = take(&glideOwed.y)
        if x == 0 && y == 0 {
            glideOwed = (0, 0)
            return (0, 0, false)
        }
        return (x, y, true)
    }

    /// The mouse wheel's own notch, already turned the way it should go:
    /// glided while smooth scrolling is on. Returns false when it is off,
    /// so the wheel's event is let through instead of lost.
    func glideWheel(x: Double, y: Double) -> Bool {
        scrollLock.lock()
        // Not into the Test Bench's catcher: a real notch turned during
        // its checks goes through as it was.
        guard scrollGlide != nil, testScrollSink == nil else { scrollLock.unlock(); return false }
        glideOwed.x += x
        glideOwed.y += y
        scrollLock.unlock()
        startGlide()
        return true
    }

    /// Drops a glide still under way, for a stop or a forced release.
    nonisolated private func cancelGlide() {
        scrollLock.lock()
        glideOwed = (0, 0)
        scrollLock.unlock()
    }

    // MARK: - Release All

    func releaseAll() {
        cancelGlide()
        // Every key goes out through keyUp, the one place that knows how to
        // release a modifier: a bare key-up event for Command or Shift
        // inherits the HID state where the key is still down, so the system
        // kept seeing the modifier held after the emergency stop, a sleep,
        // or a disconnect. Snapshot first, since keyUp mutates the set.
        // Held modifiers are released last so a letter in a chord is
        // released as the letter of that chord, the way a hand would do it.
        // Everyone lets go at once: clear the holders first, or keyUp
        // would keep a key down for a row that still claims it.
        // Mouse buttons go first, before any modifier: an Option drag lets
        // go of the button before Option, so a copy is not dropped as a
        // move. Snapshot under the lock, then release each through
        // mouseButtonUp, which posts the up event and drops the button
        // from the set itself.
        mouseLock.lock()
        mouseHolders.removeAll()
        let heldButtons = pressedMouseButtons
        // A forced release is never the first half of a double click: the
        // next press after a preset switch or a pause goes out as click 1.
        // Under the lock, with the rest of the click record.
        lastClickTime = 0
        mouseLock.unlock()
        for button in heldButtons {
            mouseButtonUp(button)
        }

        keyHolders.removeAll()
        repeatOwners.removeAll()
        for timer in repeatTimers.values { timer.cancel() }
        repeatTimers.removeAll()
        let held = pressedKeys.sorted { a, b in
            let aMod = modifierFlags(for: a) != nil
            let bMod = modifierFlags(for: b) != nil
            return !aMod && bMod
        }
        for key in held { keyUp(key) }
        pressedKeys.removeAll()
        mirrorOwnModifierBits()
        keyScopes.removeAll()
        ownerScopes.removeAll()
        postedKeys.removeAll()
        standaloneModifiers.removeAll()
        refreshMouseFlagsCache()
    }

    /// After a crash or force quit, a modifier or mouse button this app was
    /// holding stays down system-wide (Command held forever, a stuck drag),
    /// and a relaunch did not clear it. Let go of any that the system still
    /// reports down. Called once at launch when the last run ended with a
    /// preset running.
    func releaseLeftoversFromLastRun() {
        let modifiers: [CGKeyCode] = [56, 60, 59, 62, 58, 61, 55, 54, 63]
        for vk in modifiers where CGEventSource.keyState(.combinedSessionState, key: vk) {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: vk, keyDown: false) {
                up.type = .flagsChanged
                up.flags = []
                taggedPost(up)
            }
        }
        // Ordinary keys too (a game preset holding W), and every mouse
        // button, side buttons included.
        let modifierSet = Set(modifiers)
        for vk in Set(KeyCodeMap.hidToVirtualKeyCode.values) where !modifierSet.contains(CGKeyCode(vk))
            && CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(vk)) {
            if let up = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(vk), keyDown: false) {
                up.flags = []
                taggedPost(up)
            }
        }
        let point = pointerLocationCG()
        for number in 0..<32 {
            // CGMouseButton names only buttons 0 to 2, so only those can be
            // asked whether they are down; the side buttons are let go of
            // unasked, since an up for a button not held changes nothing.
            let button = CGMouseButton(rawValue: UInt32(number)) ?? .center
            if number < 3, !CGEventSource.buttonState(.combinedSessionState, button: button) { continue }
            let type: CGEventType = number == 0 ? .leftMouseUp : (number == 1 ? .rightMouseUp : .otherMouseUp)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                mouseCursorPosition: point, mouseButton: button) {
                up.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
                taggedPost(up)
            }
        }
    }

    // MARK: Own-posted record

    /// The virtual keys and mouse buttons this app itself has posted down
    /// and not yet up, kept under a lock of their own so a thread other than
    /// main (the freeze watchdog, the SIGTERM fallback) can let go of exactly
    /// these while main is hung. The session's own key state is not used for
    /// that: it also reports the keys the person is holding during the hang.
    /// Written where the events go out (postPlainKey, postModifierChange,
    /// postMouseButton), so it tracks postedKeys and pressedMouseButtons.
    private let ownPostedLock = NSLock()
    private var ownPostedKeys: Set<Int> = []
    private var ownPostedButtons: Set<Int> = []
    /// The media and brightness keys (HID codes in specialKeyMap) posted
    /// down as NX system events, released the same way.
    private var ownPostedSpecialKeys: Set<Int> = []

    private func noteOwnPost(key virtualCode: Int, down: Bool) {
        ownPostedLock.lock()
        if down { ownPostedKeys.insert(virtualCode) } else { ownPostedKeys.remove(virtualCode) }
        ownPostedLock.unlock()
    }

    private func noteOwnPost(button: Int, down: Bool) {
        ownPostedLock.lock()
        if down { ownPostedButtons.insert(button) } else { ownPostedButtons.remove(button) }
        ownPostedLock.unlock()
    }

    private func noteOwnPost(specialKey hidCode: Int, down: Bool) {
        ownPostedLock.lock()
        if down { ownPostedSpecialKeys.insert(hidCode) } else { ownPostedSpecialKeys.remove(hidCode) }
        ownPostedLock.unlock()
    }

    /// releaseAll with the own-posted record kept. With the Accessibility
    /// permission just taken away the ups go out but macOS drops them, so
    /// what was down may still be down when the permission comes back;
    /// releaseOwnPostedLeftovers lets go of it then.
    func releaseAllKeepingOwnRecord() {
        ownPostedLock.lock()
        let keys = ownPostedKeys, buttons = ownPostedButtons, special = ownPostedSpecialKeys
        ownPostedLock.unlock()
        releaseAll()
        ownPostedLock.lock()
        ownPostedKeys.formUnion(keys)
        ownPostedButtons.formUnion(buttons)
        ownPostedSpecialKeys.formUnion(special)
        ownPostedLock.unlock()
        refreshMouseFlagsCache()
    }

    /// After the watchdog's sweep, while main is hung: the posters that
    /// need no main (a macro's glide, a scroll tail) would go on reading the
    /// held buttons and flags it just let go of, posting drags after the
    /// mouse up. The ups went out already, so nothing is owed for these.
    nonisolated func forgetHeldPointerState() {
        mouseLock.lock()
        pressedMouseButtons.removeAll()
        cachedMouseFlags = ([], [])
        mouseLock.unlock()
        cancelGlide()
    }

    /// Let go of what this app posted down itself and nothing else: a key
    /// the person is physically holding during a beachball is left alone.
    /// Safe from any thread; the main-thread held sets are not touched, so
    /// releaseAll squares them up once main answers again. Mouse buttons
    /// first, then ordinary keys, then modifiers, as releaseAll orders them,
    /// and the media keys last.
    nonisolated func releaseOwnPostedLeftovers() {
        ownPostedLock.lock()
        let keys = ownPostedKeys
        let buttons = ownPostedButtons
        let special = ownPostedSpecialKeys
        ownPostedKeys.removeAll()
        ownPostedButtons.removeAll()
        ownPostedSpecialKeys.removeAll()
        ownPostedLock.unlock()
        guard !keys.isEmpty || !buttons.isEmpty || !special.isEmpty else { return }

        let point = pointerLocationCG()
        for number in buttons.sorted() where number >= 0 && number < 32 {
            let button = CGMouseButton(rawValue: UInt32(number)) ?? .center
            let type: CGEventType = number == 0 ? .leftMouseUp : (number == 1 ? .rightMouseUp : .otherMouseUp)
            if let up = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                mouseCursorPosition: point, mouseButton: button) {
                up.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
                taggedPost(up)
            }
        }
        let modifiers: Set<Int> = [56, 60, 59, 62, 58, 61, 55, 54, 63]
        let ordered = keys.sorted { a, b in !modifiers.contains(a) && modifiers.contains(b) }
        for vk in ordered {
            guard let up = CGEvent(keyboardEventSource: eventSource, virtualKey: CGKeyCode(vk), keyDown: false) else { continue }
            if modifiers.contains(vk) { up.type = .flagsChanged }
            up.flags = []
            taggedPost(up)
        }
        for hidCode in special.sorted() {
            postSpecialKey(hidCode, keyDown: false)
        }
    }

    /// Forget when this app last changed each modifier itself. Called on
    /// the main thread when the Accessibility permission comes back.
    func clearOwnModifierChanges() {
        lastOwnModifierChange.removeAll()
        refreshMouseFlagsCache()
    }

    /// True while this app holds the key down itself. Read on the main
    /// thread, where keys are pressed and released.
    func isHolding(_ hidCode: Int) -> Bool { pressedKeys.contains(hidCode) }

    /// The side bits of the modifiers this app holds, as posted on its
    /// own events; the input poll masks them out of the session's flags.
    func ownDeviceModifierBits() -> UInt { UInt(deviceModifierBits().rawValue) }

    /// The same bits from any thread, for the key and button taps, which run
    /// on their own and cannot read `pressedKeys`: a mirror written on main
    /// after each change to a held modifier.
    func ownModifierBitsSnapshot() -> UInt {
        ownModifierLock.lock()
        defer { ownModifierLock.unlock() }
        return ownModifierBitsMirror
    }
    private let ownModifierLock = NSLock()
    private var ownModifierBitsMirror: UInt = 0
    private func mirrorOwnModifierBits() {
        let bits = UInt(deviceModifierBits().rawValue)
        ownModifierLock.lock()
        ownModifierBitsMirror = bits
        ownModifierLock.unlock()
    }

    /// Let go of what owners starting with `prefix` hold (a controller group's
    /// rows, "2:" for group 2). A key or button another owner still holds
    /// stays down.
    func releaseOwners(withPrefix prefix: String) {
        // Buttons, then keys, then modifiers, the order a hand lets go in.
        mouseLock.lock()
        let buttons = mouseHolders.filter { $0.value.contains(where: { $0.hasPrefix(prefix) }) }
        mouseLock.unlock()
        for (button, holders) in buttons {
            for owner in holders where owner.hasPrefix(prefix) { mouseButtonUp(button, owner: owner) }
        }
        let keys = keyHolders.filter { $0.value.contains(where: { $0.hasPrefix(prefix) }) }
            .sorted { a, b in modifierFlags(for: a.key) == nil && modifierFlags(for: b.key) != nil }
        for (code, holders) in keys {
            for owner in holders where owner.hasPrefix(prefix) { keyUp(code, owner: owner) }
        }
    }

    #if DEBUG
    /// How many keys the simulator currently holds down. Used by the smoke
    /// test to prove the emergency stop actually let go of them.
    var debugHeldKeyCount: Int { pressedKeys.count + pressedMouseButtons.count }
    #endif
}

/// Tracks and helps the user grant the macOS Accessibility permission,
/// which InputConfig needs to deliver the keyboard and mouse actions a
/// user maps to their controller. The same permission lets the app watch
/// the keyboard and mouse while a preset, Scan, or the Live Visualizer uses
/// them as inputs; nothing is recorded or sent anywhere.
///
/// macOS posts no notification when this permission changes, so we re-check
/// on app activation and via a short poll after we prompt.
@MainActor
final class AccessibilityPermissionService: ObservableObject {
    static let shared = AccessibilityPermissionService()

    /// True when the app is trusted for Accessibility (allowed to deliver
    /// synthetic keyboard/mouse events to other apps).
    @Published private(set) var isTrusted: Bool = AXIsProcessTrusted()

    private var pollTimer: Timer?
    private var pollTicks = 0

    private init() {
        // The user usually grants the permission in System Settings and then
        // switches back to us, so re-check whenever we become the active app.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // The system announces Accessibility list changes on this
        // distributed notification. The trust state lags it slightly, so
        // look again a moment later too.
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                self?.refresh()
            }
        }
        // While a preset runs, check every 10 s, so a revoke made while the
        // app sits in the background is noticed and logged instead of
        // every output silently going nowhere.
        NotificationCenter.default.addObserver(
            forName: MappingEngine.didStartNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.setRunningWatch(true) }
        }
        NotificationCenter.default.addObserver(
            forName: MappingEngine.didStopNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.setRunningWatch(false) }
        }
    }

    private var runningWatch: Timer?

    private func setRunningWatch(_ on: Bool) {
        runningWatch?.invalidate()
        runningWatch = nil
        guard on else { return }
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 2
        runningWatch = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Re-read the current trust state, publishing only on change.
    #if DEBUG
    /// Lets the debug hooks show the allowed state without a real grant.
    static var pretendTrusted = false
    #endif

    func refresh() {
        var now = AXIsProcessTrusted()
        #if DEBUG
        now = now || Self.pretendTrusted
        #endif
        if now != isTrusted {
            isTrusted = now
            // Said aloud too: the intro sheet swaps the button that had focus.
            AccessibilityNotification.Announcement(now ? String(localized: "Accessibility access granted")
                                                       : String(localized: "Accessibility access not granted")).post()
            if now {
                ActivityLog.shared.info("Permissions", "Accessibility access granted")
                // Whatever went out before the permission was taken away may
                // have landed in part: let go of what this app posted down
                // (not a key the person holds), and forget when this app last
                // touched a modifier, since those changes may never have been
                // accepted.
                InputSimulator.shared.releaseOwnPostedLeftovers()
                InputSimulator.shared.clearOwnModifierChanges()
                // The held sets still say those are down, so a stick held
                // through the grant did nothing until it was pushed again:
                // squared as after a freeze, and the next poll presses what
                // is really held.
                InputSimulator.shared.releaseAll()
                NotificationCenter.default.post(name: InputSimulator.outputsForcedReleaseNotification,
                                                object: nil, userInfo: ["reason": "accessibility"])
            } else {
                ActivityLog.shared.error("Permissions", "Accessibility access is missing: no key or mouse output can be sent until InputConfig is allowed in System Settings, Privacy & Security, \(Self.logPaneName)")
                // macOS accepts nothing from here on, so the engine's held
                // sets would only drift from what is really down. The ups
                // posted here are dropped too, so the own-posted record is
                // kept for the sweep when the permission comes back.
                InputSimulator.shared.releaseAllKeepingOwnRecord()
                // The engine squares its latches with that release, as it
                // does on pause and suspend; nothing else stops it here,
                // since MIDI, Open App, speech and lights still work.
                NotificationCenter.default.post(name: InputSimulator.outputsForcedReleaseNotification,
                                                object: nil, userInfo: ["reason": "accessibility"])
            }
        }
    }

    /// Show the standard macOS "allow Accessibility" prompt, open the
    /// Accessibility pane, and poll so our UI flips to granted the moment
    /// the user enables InputConfig.
    func requestAccess() {
        // From macOS 27.3, macOS shows no prompt and does not list the app
        // until the person adds it with the + button: the pane opens, and
        // the steps are in InputConfig's own sheet.
        if Self.usesProtectionOverride {
            refresh()
            guard !isTrusted else { return }
            openSystemSettings()
            return
        }
        // Use the literal key string rather than the global
        // `kAXTrustedCheckOptionPrompt`, which Swift 6 strict concurrency
        // rejects as a non-Sendable mutable global. The value is stable.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSystemSettings()
    }

    /// macOS 27.3 split the old Accessibility pane in two. The one that
    /// lets an app send keys and clicks is now System & App Protection
    /// Override, and an app is added to it by hand: no prompt, no row.
    nonisolated static let usesProtectionOverride: Bool = {
        #if DEBUG
        // Lets a debug launch show what macOS before 27.3 gets.
        if UserDefaults.standard.bool(forKey: "InputConfig.debug.legacyAccessibility") { return false }
        #endif
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))
    }()

    /// The pane's name as System Settings shows it.
    nonisolated static var paneTitle: String {
        usesProtectionOverride
            ? systemSettingsName("ACCESSIBILITY", fallback: "System & App Protection Override")
            : String(localized: "Accessibility")
    }
    var paneName: String { Self.paneTitle }

    /// The pane's English name, for the activity log and other English-only text.
    nonisolated static var logPaneName: String {
        usesProtectionOverride ? "System & App Protection Override" : "Accessibility"
    }

    /// Names of the buttons the steps quote, as System Settings shows them.
    var overrideButtonName: String { Self.systemSettingsName("ACCESSIBILITY_ADD_BYPASS", fallback: "Override System Protections") }
    var chooseAppsButtonName: String { Self.systemSettingsName("ACCESSIBILITY_ADD_CHOOSE_APPS", fallback: "Choose Apps") }
    var okButtonName: String { Self.systemSettingsName("BYPASS_APPROVAL_OK", fallback: "OK") }
    var allowButtonName: String { Self.systemSettingsName("ACCESSIBILITY_BYPASS_ALLOW", fallback: "Allow System & App Protection Override") }

    /// Privacy & Security's own strings, read from macOS so a step quotes
    /// exactly what is on screen, in the language System Settings uses
    /// (the Mac's, which can differ from the one chosen for this app).
    /// The English fallback is what macOS 27.3 shows.
    nonisolated private static func systemSettingsName(_ key: String, fallback: String) -> String {
        guard let value = privacyStrings?[key], !value.isEmpty else { return fallback }
        return value
    }

    #if DEBUG
    /// Whether System Settings' own strings could be read from inside the sandbox.
    nonisolated static var debugSystemTableCount: Int { privacyStrings?.count ?? 0 }
    #endif

    nonisolated private static let privacyStrings: [String: String]? = {
        let url = URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/Resources/Localizable.loctable")
        guard let all = NSDictionary(contentsOf: url) as? [String: Any] else { return nil }
        let available = all.keys.filter { $0 != "LocProvenance" }
        let macLanguages = CFPreferencesCopyValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication,
                                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] ?? ["en"]
        // The table names Chinese by region (zh_CN, zh_TW, zh_HK), macOS by script.
        let wanted = macLanguages.map { tag -> String in
            if tag.hasPrefix("zh-Hans") { return "zh_CN" }
            if tag.hasPrefix("zh-Hant") { return tag.hasSuffix("HK") || tag.hasSuffix("MO") ? "zh_HK" : "zh_TW" }
            return tag
        }
        let pick = Bundle.preferredLocalizations(from: available, forPreferences: wanted).first ?? "en"
        let table = (all[pick] as? [String: Any]) ?? (all["en"] as? [String: Any]) ?? [:]
        return table.compactMapValues { $0 as? String }
    }()

    /// Open System Settings directly to Privacy & Security -> Accessibility,
    /// and start polling for the user to toggle us on.
    func openSystemSettings() {
        if Self.usesProtectionOverride {
            // A copy the steps started hidden is unhidden, and comes forward
            // below once its window is on screen. Activated while hidden, it
            // could take the front with its window still ordered out (a
            // placeholder early in loading), leaving nothing on screen.
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.settingsID).first,
               running.isHidden {
                running.unhide()
            }
            // A cold System Settings can take ten seconds or more to draw
            // its window. Made active before that, it gave the front away
            // with no window to show (to InputConfig, or to another app),
            // and the window then opened in the Stage Manager strip. So it
            // opens in the background and comes forward once it has a
            // window, while InputConfig shows that it is waiting.
            openPaneInBackground()
            bringSettingsForwardWhenReady()
        } else {
            Self.openInFront(Self.modernPane, fallback: Self.classicPane)
        }
        startPolling()
    }

    // The modern (Ventura+) pane URL, with the classic one as a fallback.
    private static let modernPane = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
    private static let classicPane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    /// Asks System Settings for the page without making it the active app.
    private func openPaneInBackground() {
        settingsLastAsked = Date()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(Self.modernPane, configuration: config) { _, error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                let retry = NSWorkspace.OpenConfiguration()
                retry.activates = false
                NSWorkspace.shared.open(Self.classicPane, configuration: retry)
            }
        }
    }

    private var settingsLastAsked = Date.distantPast

    private var settingsForwardTimer: Timer?

    private static let settingsID = "com.apple.systempreferences"

    /// From macOS 27.3: starts System Settings hidden on the Accessibility
    /// page while the steps are read, so Open System Settings shows it at
    /// once. On a cold start the Privacy & Security page waits on the
    /// system's communicationtrustd for the blocked contacts list; on
    /// macOS 27.3 that service can exceed its memory limit and be stopped,
    /// and launchd then holds its restart for 10 seconds, so the page drew
    /// nothing for 10 to 12 seconds. Hidden, it shows no window and no
    /// Stage Manager thumbnail. The sandbox does not let InputConfig quit
    /// another app, so after Maybe Later it stays hidden until the person
    /// opens or quits System Settings.
    func prepareSystemSettings() {
        guard Self.usesProtectionOverride, !isTrusted,
              NSRunningApplication.runningApplications(withBundleIdentifier: Self.settingsID).isEmpty
        else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        NSWorkspace.shared.open(Self.modernPane, configuration: config)
    }

    /// True from opening System Settings until its window is in front, or
    /// the wait ends (the person went to another app, or 30 seconds).
    @Published private(set) var openingSettings = false

    /// While InputConfig is still the app in front, bring System Settings
    /// forward as soon as it has a window.
    private func bringSettingsForwardWhenReady() {
        settingsForwardTimer?.invalidate()
        openingSettings = true
        let started = Date()
        let settingsID = Self.settingsID
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.settingsForwardTimer != nil else { return }
                let front = NSWorkspace.shared.frontmostApplication
                let settings = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first
                let window = settings.flatMap { Self.largestWindow(of: $0.processIdentifier) }
                let settingsReady = front?.bundleIdentifier == settingsID && (window?.width ?? 0) > 200
                let personMovedOn = front != nil && front?.bundleIdentifier != settingsID
                    && front?.processIdentifier != ProcessInfo.processInfo.processIdentifier
                if settingsReady || personMovedOn || Date().timeIntervalSince(started) > 30 {
                    self.settingsForwardTimer?.invalidate()
                    self.settingsForwardTimer = nil
                    self.openingSettings = false
                    return
                }
                guard let settings else { return }
                guard window != nil else {
                    // Started hidden, System Settings does not show a window
                    // it draws after the request for the page: the window
                    // stays ordered out until it is asked again.
                    if settings.isHidden { settings.unhide() }
                    if Date().timeIntervalSince(self.settingsLastAsked) >= 2 { self.openPaneInBackground() }
                    return
                }
                guard front?.bundleIdentifier != settingsID else { return }
                NSApp.yieldActivation(to: settings)
                settings.activate(from: .current, options: [])
            }
        }
        settingsForwardTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The largest on-screen window of a process, in any size, including a
    /// Stage Manager strip thumbnail. Window bounds and owners are readable
    /// without any permission.
    private static func largestWindow(of pid: pid_t) -> CGSize? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return nil }
        var best: CGSize?
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds), r.width > 40, r.height > 40 else { continue }
            if (best.map { r.width * r.height > $0.width * $0.height }) ?? true { best = r.size }
        }
        return best
    }

    /// Brings InputConfig back to the front while another app is active.
    /// Since macOS 14 a background app's own activate() is refused; opening
    /// this copy of the app through Launch Services brings the running one
    /// forward.
    static func bringAppToFront() {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
    }

    /// Opens a URL with the app that handles it brought to the front.
    /// Since macOS 14 an app opened by another comes forward only if it
    /// is asked to and the one opening it hands the front over; a plain
    /// open left System Settings behind InputConfig, or parked in the
    /// Stage Manager strip, when it was not already running.
    static func openInFront(_ url: URL, fallback: URL? = nil) {
        if let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
           let id = Bundle(url: handler)?.bundleIdentifier {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: id)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(url, configuration: config) { app, error in
            DispatchQueue.main.async {
                if error != nil, let fallback {
                    openInFront(fallback)
                } else {
                    // A cold launch can take a few seconds; ask again once
                    // it is up, in case the first request came too early.
                    app?.activate(from: .current, options: [])
                }
            }
        }
    }

    /// Reveal the running copy of the app in the Finder, so it can be
    /// dragged into the Accessibility list when the switch will not stick.
    /// `Bundle.main` is wherever this build lives, so it is right for the
    /// App Store copy in Applications and for a development build alike.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Poll the trust state for up to ~2 minutes (TCC changes aren't
    /// observable), stopping early once granted.
    func startPolling() {
        pollTimer?.invalidate()
        pollTicks = 0
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.refresh()
                self.pollTicks += 1
                if self.isTrusted || self.pollTicks >= 120 {
                    self.pollTimer?.invalidate()
                    self.pollTimer = nil
                }
            }
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

/// Registers one system-wide keyboard shortcut (Control + Option + Command +
/// P) that toggles the most recently used preset on or off, even while another
/// app is in front. Uses Carbon's `RegisterEventHotKey`, which is allowed
/// inside the App Sandbox and needs no extra entitlement or permission. When
/// the chord is pressed it posts `toggleNotification`; ContentView listens and
/// performs the toggle on the main actor. Off by default; the user opts in
/// from Settings.
/// One Carbon event handler for every global shortcut in the app.
///
/// Carbon delivers hot-key presses to every installed handler, so a
/// per-service handler that ignores the event's ID fires on shortcuts it
/// does not own. This owns the single handler, reads the ID off the
/// event, and calls only the action registered for it.
final class HotKeyCenter: @unchecked Sendable {
    static let shared = HotKeyCenter()

    private let lock = NSLock()
    private var handlerRef: EventHandlerRef?
    private var actions: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var chords: [UInt32: (keyCode: UInt32, modifiers: UInt32)] = [:]
    /// Chords let go while a shortcut recorder listens; they come back on resume.
    private var suspended: Set<UInt32> = []
    private var suspendDepth = 0
    private var nextID: UInt32 = 1

    private init() {}

    /// Registers a system-wide chord. Returns a token for `unregister`, or
    /// nil when the chord is unavailable (usually another app owns it).
    @discardableResult
    /// Whether a key press with these flags is one of the app's own
    /// shortcuts (the emergency stop, a preset's shortcut). The key block
    /// runs ahead of the shortcut matching, so it must never swallow one.
    func isShortcut(virtualKey: Int, flags: CGEventFlags) -> Bool {
        var mask: UInt32 = 0
        if flags.contains(.maskCommand) { mask |= UInt32(cmdKey) }
        if flags.contains(.maskShift) { mask |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { mask |= UInt32(optionKey) }
        if flags.contains(.maskControl) { mask |= UInt32(controlKey) }
        lock.lock()
        defer { lock.unlock() }
        return chords.values.contains { $0.keyCode == UInt32(virtualKey) && $0.modifiers == mask }
    }

    func register(keyCode: UInt32, modifiers: UInt32,
                  action: @escaping () -> Void) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        guard installHandlerLocked() else { return nil }

        let id = nextID
        nextID &+= 1
        // While a recorder listens, a new chord waits for the resume like
        // the others; registered live, a preset could take the emergency
        // stop's chord while it was let go.
        if suspendDepth > 0 {
            chords[id] = (keyCode, modifiers)
            actions[id] = action
            suspended.insert(id)
            return id
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4A4B4350), id: id)  // 'JKCP'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("HotKeyCenter: RegisterEventHotKey failed (status \(status)); the chord may be taken by another app")
            return nil
        }
        refs[id] = ref
        chords[id] = (keyCode, modifiers)
        actions[id] = action
        return id
    }

    func unregister(_ token: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        if let ref = refs.removeValue(forKey: token) { UnregisterEventHotKey(ref) }
        actions.removeValue(forKey: token)
        chords.removeValue(forKey: token)
        suspended.remove(token)
    }

    /// Let go of every chord while a shortcut recorder listens. A registered
    /// hot key never reaches the app as a key press, so recording one of
    /// InputConfig's own chords ran its action (a stop, a preset switch)
    /// instead of reaching the recorder and its refusal message.
    func suspendAll() {
        lock.lock()
        defer { lock.unlock() }
        suspendDepth += 1
        guard suspendDepth == 1 else { return }
        for (id, ref) in refs {
            UnregisterEventHotKey(ref)
            suspended.insert(id)
        }
        refs.removeAll()
    }

    /// Take the chords back, each under its old ID so its action still fires.
    /// `first` are taken back before the rest (the emergency stop's). The
    /// IDs that could not be taken back are returned and kept in
    /// `lostOnResume`.
    @discardableResult
    func resumeAll(first: Set<UInt32> = []) -> Set<UInt32> {
        let failed = resumeAllLocked(first: first)
        // The preset chords that were lost, so Settings and the editor can
        // say so; the stop's own, the caller looks after. Outside the lock:
        // the service registers again from there.
        if !failed.isEmpty { PresetHotKeyService.shared.noteLost(tokens: failed) }
        return failed
    }

    private func resumeAllLocked(first: Set<UInt32>) -> Set<UInt32> {
        lock.lock()
        defer { lock.unlock() }
        guard suspendDepth > 0 else { return [] }
        suspendDepth -= 1
        guard suspendDepth == 0 else { return [] }
        var failed = Set<UInt32>()
        let order = suspended.sorted { a, b in first.contains(a) && !first.contains(b) }
        for id in order {
            guard let c = chords[id] else { continue }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(c.keyCode, c.modifiers,
                                             EventHotKeyID(signature: OSType(0x4A4B4350), id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                refs[id] = ref
            } else {
                NSLog("HotKeyCenter: could not take a chord back after recording (status \(status))")
                failed.insert(id)
                actions.removeValue(forKey: id)
                chords.removeValue(forKey: id)
            }
        }
        suspended.removeAll()
        lostOnResume = failed
        return failed
    }

    /// Chords whose registration failed when a recorder let them go again.
    private(set) var lostOnResume: Set<UInt32> = []

    /// Called from the C callback with the ID read off the event.
    fileprivate func fire(_ id: UInt32) {
        lock.lock()
        let action = actions[id]
        lock.unlock()
        action?()
    }

    private func installHandlerLocked() -> Bool {
        if handlerRef != nil { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(),
                                         hotKeyDispatchCallback, 1, &spec, nil, &handlerRef)
        guard status == noErr else {
            NSLog("HotKeyCenter: InstallEventHandler failed (status \(status)); global shortcuts are unavailable")
            handlerRef = nil
            return false
        }
        return true
    }
}

/// Capture-free C callback: reads the hot-key ID off the event and hands it
/// to the center on the main queue.
private let hotKeyDispatchCallback: EventHandlerUPP = { _, eventRef, _ -> OSStatus in
    guard let eventRef else { return noErr }
    var hkID = EventHotKeyID()
    let status = GetEventParameter(eventRef,
                                   EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &hkID)
    guard status == noErr else { return noErr }
    let id = hkID.id
    DispatchQueue.main.async { HotKeyCenter.shared.fire(id) }
    return noErr
}

/// A recorded chord: a virtual key code plus Carbon modifier mask.
struct HotKeySpec: Codable, Hashable {
    var keyCode: UInt32
    var modifiers: UInt32

    /// "Control Option Command period", for VoiceOver and spoken text: the
    /// modifier glyphs as words, and the key's mark by name (VoiceOver drops
    /// a lone ".", ":" or "-" at its default punctuation level).
    var spokenString: String {
        var words: [String] = []
        if modifiers & UInt32(controlKey) != 0 { words.append(String(localized: "Control")) }
        if modifiers & UInt32(optionKey)  != 0 { words.append(String(localized: "Option")) }
        if modifiers & UInt32(shiftKey)   != 0 { words.append(String(localized: "Shift")) }
        if modifiers & UInt32(cmdKey)     != 0 { words.append(String(localized: "Command")) }
        return (words + [Self.spokenKey(HotKeySpec.keyName(for: keyCode))]).joined(separator: " ")
    }

    /// Each punctuation mark a key name can be, as its spoken word. Built
    /// once: every binding row's VoiceOver label reads it on each render,
    /// and the app's language changes only with a relaunch.
    static let spokenMarkWords: [String: String] = [
        ".": String(localized: "period"), ",": String(localized: "comma"), "/": String(localized: "slash"),
        ";": String(localized: "semicolon"), ":": String(localized: "colon"),
        "!": String(localized: "exclamation mark"), "-": String(localized: "hyphen"),
        "=": String(localized: "equals sign"), "?": String(localized: "question mark"),
        "'": String(localized: "apostrophe"), "esc": String(localized: "escape"),
        "[": String(localized: "left bracket"), "]": String(localized: "right bracket"),
        "\\": String(localized: "backslash"), "`": String(localized: "grave accent"),
        "^": String(localized: "caret"), "<": String(localized: "less than"),
        "#": String(localized: "number sign"), "\u{00B4}": String(localized: "acute accent"),
        "*": String(localized: "asterisk"),
    ]

    /// A key name with its punctuation mark spoken as a word.
    static func spokenKey(_ key: String) -> String {
        let bare = key.hasPrefix("\u{200F}") ? String(key.dropFirst()) : key
        return spokenMarkWords[bare] ?? key
    }

    /// Text for VoiceOver with each lone mark ("Command + .") as its word.
    static func spokenMarks(in text: String) -> String {
        text.components(separatedBy: " ").map { spokenKey($0) }.joined(separator: " ")
    }

    /// A message for VoiceOver with each chord in it ("\u{2303}\u{2325}\u{2318}.") read as words,
    /// since a voice says the glyphs oddly and drops the key's mark.
    static func speakingChords(in text: String) -> String {
        let words: [Character: String] = ["\u{2303}": String(localized: "Control"), "\u{2325}": String(localized: "Option"),
                                          "\u{21E7}": String(localized: "Shift"), "\u{2318}": String(localized: "Command")]
        var out = ""
        var i = text.startIndex
        while i < text.endIndex {
            guard words[text[i]] != nil else { out.append(text[i]); i = text.index(after: i); continue }
            var mods: [String] = []
            while i < text.endIndex, let w = words[text[i]] { mods.append(w); i = text.index(after: i) }
            var key = ""
            while i < text.endIndex, !text[i].isWhitespace, words[text[i]] == nil { key.append(text[i]); i = text.index(after: i) }
            var tail = ""
            // A mark key is one character; the rest is the sentence, which
            // in Japanese and Chinese runs on with no space after the chord.
            if let first = key.first, spokenKey(String(first)) != String(first) {
                tail = String(key.dropFirst())
                key = String(first)
            } else if key.unicodeScalars.contains(where: { $0.value > 0x2E7F }) {
                // A word key followed by CJK text: the key is the Latin part.
                let latin = key.prefix { $0.unicodeScalars.allSatisfy { $0.value < 0x2E80 } }
                tail = String(key.dropFirst(latin.count))
                key = String(latin)
            }
            // The sentence's own period after a chord on the period key.
            if key.count > 1, let last = key.last, ".,".contains(last) { tail = String(last) + tail; key.removeLast() }
            out += (mods + (key.isEmpty ? [] : [spokenKey(key)])).joined(separator: " ") + tail
        }
        return out
    }

    /// Chord as the user reads it, e.g. "Control Option Command ." using the
    /// standard macOS glyphs.
    var displayString: String {
        var out = ""
        if modifiers & UInt32(controlKey) != 0 { out += "\u{2303}" }
        if modifiers & UInt32(optionKey)  != 0 { out += "\u{2325}" }
        if modifiers & UInt32(shiftKey)   != 0 { out += "\u{21E7}" }
        if modifiers & UInt32(cmdKey)     != 0 { out += "\u{2318}" }
        // No right-to-left mark inside the chord: it lays out like F1 to F12.
        return out + HotKeySpec.keyName(for: keyCode).withoutRTLMark
    }

    /// True when this is a bare key you would normally type, so registering
    /// it system-wide would swallow it everywhere. Function keys, arrows and
    /// the navigation cluster are fine on their own.
    /// A plain key, Shift with a key that types (Shift slash is "?"), or
    /// Option with one (Option E is the accent key, and on a German layout
    /// Option L is @): a hot key takes that character away from every app.
    var stealsATypingKey: Bool {
        let typingMods: Set<UInt32> = [0, UInt32(shiftKey), UInt32(optionKey), UInt32(optionKey | shiftKey)]
        guard typingMods.contains(modifiers) else { return false }
        switch Int(keyCode) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8,
             kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
             kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Help,
             kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            return false
        default:
            return true
        }
    }

    static func keyName(for code: UInt32) -> String {
        switch Int(code) {
        // A punctuation key by what its keycap shows on the layout, the
        // same as every other key and the rows (the period key of a US
        // keyboard is the colon of a French one); the US mark when the
        // layout gives none.
        case kVK_ANSI_Period: return KeyCodeMap.name(for: ExternalInputDeviceService.inputCode(forVirtualKeyCode: Int(code)))
        case kVK_ANSI_Comma:  return KeyCodeMap.name(for: ExternalInputDeviceService.inputCode(forVirtualKeyCode: Int(code)))
        case kVK_ANSI_Slash:  return KeyCodeMap.name(for: ExternalInputDeviceService.inputCode(forVirtualKeyCode: Int(code)))
        case kVK_Escape:      return "esc"
        case kVK_Space:       return String(localized: "space", comment: "The Space bar in a keyboard shortcut, lowercase like esc")
        case kVK_Delete:      return String(localized: "delete", comment: "The Delete key in a keyboard shortcut, lowercase like esc")
        case kVK_F1:  return "F1";  case kVK_F2:  return "F2"
        case kVK_F3:  return "F3";  case kVK_F4:  return "F4"
        case kVK_F5:  return "F5";  case kVK_F6:  return "F6"
        case kVK_F7:  return "F7";  case kVK_F8:  return "F8"
        case kVK_F9:  return "F9";  case kVK_F10: return "F10"
        case kVK_F11: return "F11"; case kVK_F12: return "F12"
        default:
            // What the keycap shows under the current layout (the Y of a
            // German keyboard, not the US Z), or the key's name in the app's
            // language.
            return KeyCodeMap.name(for: ExternalInputDeviceService.inputCode(forVirtualKeyCode: Int(code)))
        }
    }
}

/// The app-wide kill switch.
///
/// One rule: this only ever STOPS. It never activates a preset, so it is
/// safe to hit when you cannot see the screen or do not know what state the
/// app is in. It is reachable three ways, deliberately redundant, because
/// the whole point is that one of them is available when the others are not:
/// a system-wide chord, holding a button on the controller itself, and the
/// menu bar. The controller path matters most: if a preset has taken over
/// the keyboard and mouse, the controller may be the only input you have.
final class EmergencyStopService: @unchecked Sendable {
    static let shared = EmergencyStopService()

    /// Posted after a stop so the UI can deactivate the preset and confirm.
    static let stoppedNotification = Notification.Name("InputConfig.EmergencyStopped")

    static let enabledKey       = "InputConfig.panicHotkeyEnabled"
    static let keyCodeKey       = "InputConfig.panicKeyCode"
    static let modifiersKey     = "InputConfig.panicModifiers"
    static let controllerKey    = "InputConfig.panicControllerEnabled"
    static let controllerBtnKey = "InputConfig.panicControllerButton"
    static let holdSecondsKey   = "InputConfig.panicHoldSeconds"
    /// The default hold is Back and Start together: Back alone is bound in
    /// Easy Browse and every game preset, and a slow press of it (common with
    /// limited motor control) stopped the preset with no warning.
    static let withStartKey     = "InputConfig.panicControllerWithStart"
    static let startButton = 9

    /// Control + Option + Command + period. Period is the Mac's cancel key,
    /// and the three modifiers keep it clear of anything an app or game binds.
    static let defaultSpec = HotKeySpec(keyCode: UInt32(kVK_ANSI_Period),
                                        modifiers: UInt32(controlKey | optionKey | cmdKey))
    /// Back / Share / View / Minus: on every mainstream controller, rarely
    /// mapped, and never held down in a game. Home / PS is avoided because
    /// macOS Game Mode can swallow it before the app sees it.
    static let defaultControllerButton = 8
    /// Long enough that no game action ever holds the button this long.
    static let defaultHoldSeconds = 3.0

    private var token: UInt32?
    private var shiftToken: UInt32?
    private(set) var isRegistered = false
    /// The stop's hot-key IDs, which a recorder takes back first.
    var tokens: Set<UInt32> { Set([token, shiftToken].compactMap { $0 }) }

    private init() {}

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            enabledKey: true,
            keyCodeKey: Int(defaultSpec.keyCode),
            modifiersKey: Int(defaultSpec.modifiers),
            controllerKey: true,
            controllerBtnKey: defaultControllerButton,
            holdSecondsKey: defaultHoldSeconds,
            withStartKey: true,
        ])
    }

    var spec: HotKeySpec {
        let d = UserDefaults.standard
        // UInt32(exactly:): a negative or huge stored value (a hand-edited
        // plist or an odd backup) trapped here on every launch.
        let code = (d.object(forKey: Self.keyCodeKey) as? Int).flatMap { UInt32(exactly: $0) }
        let mods = (d.object(forKey: Self.modifiersKey) as? Int).flatMap { UInt32(exactly: $0) }
        let stored = HotKeySpec(keyCode: code ?? Self.defaultSpec.keyCode,
                                modifiers: mods ?? Self.defaultSpec.modifiers)
        // The default chord is on whatever key types a period on this
        // layout (help and Settings call it period); on AZERTY, Dvorak and
        // Turkish the US period position types something else.
        // Only when the default was never recorded: a chord the person
        // pressed is registered as pressed, even when it matches the US one.
        // Read from the app's own domain: the registered defaults always
        // answer object(forKey:), so the chord looked recorded.
        let own = Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) }
        let recorded = own?[Self.keyCodeKey] != nil || own?[Self.modifiersKey] != nil
        if !recorded, stored == Self.defaultSpec,
           let period = SystemActionService.virtualKey(typing: ".", command: true),
           !SystemActionService.keypadKeys.contains(period), period != Int(Self.defaultSpec.keyCode) {
            return HotKeySpec(keyCode: UInt32(period), modifiers: stored.modifiers)
        }
        return stored
    }

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    // The engine asks for these on every poll frame, so they are cached in
    // memory rather than read from UserDefaults each time. A preference read
    // walks the CFPreferences search list, which was costing a third of the
    // poll loop at 120 Hz. Refreshed whenever defaults change.
    private var cachedHoldEnabled = true
    private var cachedButton = EmergencyStopService.defaultControllerButton
    private var cachedHoldSeconds = EmergencyStopService.defaultHoldSeconds
    private var cachedWithStart = true
    private var defaultsObserver: NSObjectProtocol?

    var controllerHoldEnabled: Bool { cachedHoldEnabled }
    var controllerButton: Int { cachedButton }
    var holdSeconds: Double { cachedHoldSeconds }
    /// Whether the hold needs Start (9) held with the button: on by default
    /// for the default button, off for any button picked in Settings.
    var holdNeedsStart: Bool { cachedWithStart && cachedButton == Self.defaultControllerButton }

    /// The Access Controller cannot press Back and Start together; its
    /// Options socket alone does the default hold (MappingEngine.emergencyHoldIsDown).
    var accessControllerHoldNote: String {
        cachedButton == Self.defaultControllerButton
            ? String(localized: " (socket 7 alone on an Access Controller, Minus or Plus alone on a single Joy-Con, Start alone on a controller with no Back button)") : ""
    }

    /// The same note cut to the controllers connected now, for the menu bar,
    /// where all three cases at once ran to four lines. Empty when none of
    /// those controllers is connected.
    @MainActor func connectedHoldNote(service: GameControllerService?) -> String {
        guard cachedButton == Self.defaultControllerButton, let service else { return "" }
        let noBack: Set<ControllerModelID> = [.gameCubeAdapter, .gameCubeSwitch2, .nsoN64, .nsoGenesis]
        var notes: [String] = []
        for slot in service.controllerDetails.keys.sorted() {
            let layout = ControllerLayoutResolver.cachedMatch(service: service, slot: slot)?.id
            let note: String?
            if layout == .psAccess {
                note = String(localized: "socket 7 alone on the Access Controller")
            } else if layout == .joyConLeft || layout == .joyConRight {
                note = String(localized: "Minus or Plus alone on the Joy-Con")
            } else if let model = ControllerLayoutResolver.cachedMatchIncludingHidden(service: service, slot: slot), noBack.contains(model) {
                note = String(localized: "Start alone on a controller with no Back button")
            } else {
                note = nil
            }
            if let note, !notes.contains(note) { notes.append(note) }
        }
        return notes.isEmpty ? "" : " (" + LocalizedList.or(notes) + ")"
    }

    /// VoiceOver keeps Control Option chords for itself; Control Option
    /// Tab passes the next keystroke through to the app.
    var voiceOverChordNote: String {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return "" }
        let m = spec.modifiers
        guard m & UInt32(controlKey) != 0, m & UInt32(optionKey) != 0 else { return "" }
        return String(localized: " (with VoiceOver on, press Control Option Tab first)")
    }

    /// Set by the stop's observer, which runs before the spoken line: the
    /// restart is promised only when the stop stopped a preset.
    var lastStopStoppedSomething = false

    /// The family and model names of the first connected controller, set
    /// by the menu bar controller, so the hold is named the way that pad
    /// prints it.
    @MainActor static var connectedFamily: () -> FaceLetters? = { nil }
    @MainActor static var connectedModel: () -> ButtonNames.ModelNames = { .none }

    /// A hold button's name: the connected pad's own ("Create" and
    /// "Options" on a DualSense), else the generic one ("Back / Share /
    /// Select"). Short is the everyday first name ("Back").
    @MainActor static func holdButtonName(_ index: Int, short: Bool) -> String {
        let full: String
        // A pad's own name for that button (SHARE on a DualShock 4), then its
        // family's; not for pads that number their buttons their own way
        // (the Steam and GameCube controllers), where index 8 is another
        // button and the hold is read through a map.
        if let renamed = connectedModel().renamed[index] {
            full = LayoutText.t(renamed)
        } else if let family = connectedFamily(), !ButtonNames.ownNumbering(family),
                  let own = ButtonNames.name(index, family: family) {
            full = own
        } else {
            full = BindingRowView.standardButtonLabels.first { $0.index == index }?.label ?? String(localized: "Button \(index)")
        }
        guard short else { return full }
        let first = full.components(separatedBy: " / ").first ?? full
        return first.components(separatedBy: " (").first ?? first
    }

    /// Pull the controller-hold settings into memory. Called at registration
    /// and whenever any default changes.
    func refreshCachedSettings() {
        let d = UserDefaults.standard
        cachedHoldEnabled = d.bool(forKey: Self.controllerKey)
        cachedButton = (d.object(forKey: Self.controllerBtnKey) as? Int)
            ?? Self.defaultControllerButton
        cachedWithStart = d.bool(forKey: Self.withStartKey)
        let secs = d.double(forKey: Self.holdSecondsKey)
        cachedHoldSeconds = secs > 0 ? secs : Self.defaultHoldSeconds
    }

    private func observeDefaults() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            // Not queue: .main, which made a write from any other thread
            // (the freeze watchdog's) wait for the main thread.
            DispatchQueue.main.async { self?.refreshCachedSettings() }
        }
    }

    /// Tries a stop chord that failed again each time this app comes to the
    /// front, as preset chords are: once another app let it go, the stop
    /// stayed off until a relaunch.
    private var registrationRetry: NSObjectProtocol?

    /// (Re-)register the chord to match the current settings. Safe to call
    /// repeatedly; it tears down the previous registration first.
    @discardableResult
    func refreshRegistration(quiet: Bool = false) -> Bool {
        refreshCachedSettings()
        MainActor.assumeIsolated { InputSimulator.shared.watchLayout() }
        observeDefaults()
        if let t = token { HotKeyCenter.shared.unregister(t); token = nil }
        if let t = shiftToken { HotKeyCenter.shared.unregister(t); shiftToken = nil }
        isRegistered = false
        guard isEnabled else { return true }
        let s = spec
        guard let t = HotKeyCenter.shared.register(keyCode: s.keyCode, modifiers: s.modifiers,
                                                   action: { EmergencyStopService.shared.stop(reason: .hotkey) })
        else {
            if !quiet {
                ActivityLog.shared.warning("Emergency stop", "The shortcut \(s.displayString) is taken by another app; the keyboard emergency stop is off")
            }
            if registrationRetry == nil {
                registrationRetry = NotificationCenter.default.addObserver(
                    forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
                ) { _ in
                    let stop = EmergencyStopService.shared
                    if stop.isEnabled, !stop.isRegistered { stop.refreshRegistration(quiet: true) }
                }
            }
            return false
        }
        token = t
        // A preset holding Shift (a sprint toggle) adds Shift to the chord,
        // and hot keys match their modifiers exactly, so the same chord with
        // Shift stops too. Best effort: it may be taken by another app.
        if s.modifiers & UInt32(shiftKey) == 0 {
            shiftToken = HotKeyCenter.shared.register(keyCode: s.keyCode, modifiers: s.modifiers | UInt32(shiftKey),
                                                      action: { EmergencyStopService.shared.stop(reason: .hotkey) })
        }
        isRegistered = true
        // Registered now, so a later conflict on the same chord warns again.
        UserDefaults.standard.removeObject(forKey: "InputConfig.emergencyStopWarnedChord")
        return true
    }

    /// The chord plus Shift, also registered while the chord has no Shift
    /// of its own. Nil when the chord already includes Shift.
    var shiftVariant: HotKeySpec? {
        let s = spec
        guard s.modifiers & UInt32(shiftKey) == 0 else { return nil }
        return HotKeySpec(keyCode: s.keyCode, modifiers: s.modifiers | UInt32(shiftKey))
    }

    /// True when the chord, or its Shift variant, is exactly this one.
    func claims(_ other: HotKeySpec) -> Bool {
        other == spec || other == shiftVariant
    }

    /// A preset's own shortcut wins over the extra Shift chord: the stop
    /// registers first at launch, which took that preset's shortcut away.
    @discardableResult
    func yieldShiftVariant(to other: HotKeySpec) -> Bool {
        guard let t = shiftToken, other == shiftVariant else { return false }
        HotKeyCenter.shared.unregister(t)
        shiftToken = nil
        return true
    }

    /// Takes the Shift chord back once no preset holds it: given away, it was
    /// never returned, so the stop failed while a preset held Shift.
    func reclaimShiftVariant(presets: [Preset]) {
        reclaimShiftVariant(specs: presets.compactMap(\.activateHotKey))
    }

    /// The same, given the chords alone.
    func reclaimShiftVariant(specs: [HotKeySpec]) {
        guard isRegistered, shiftToken == nil, let variant = shiftVariant,
              !specs.contains(variant) else { return }
        shiftToken = HotKeyCenter.shared.register(keyCode: variant.keyCode, modifiers: variant.modifiers,
                                                  action: { EmergencyStopService.shared.stop(reason: .hotkey) })
    }

    /// Record a new chord and switch the keyboard stop on with it. When the
    /// chord cannot be registered, the previous chord and switch come back.
    @discardableResult
    func trySpec(_ newSpec: HotKeySpec) -> Bool {
        let d = UserDefaults.standard
        let previous = spec
        let wasEnabled = isEnabled
        // Whether the chord had ever been recorded (in the app's own domain,
        // not the registered defaults): a chord never recorded goes back to
        // never recorded, so the default keeps following the layout's
        // period key instead of being written down as the US one.
        let own = Bundle.main.bundleIdentifier.flatMap { d.persistentDomain(forName: $0) }
        let wasRecorded = own?[Self.keyCodeKey] != nil || own?[Self.modifiersKey] != nil
        d.set(Int(newSpec.keyCode), forKey: Self.keyCodeKey)
        d.set(Int(newSpec.modifiers), forKey: Self.modifiersKey)
        d.set(true, forKey: Self.enabledKey)
        if refreshRegistration() { return true }
        if wasRecorded {
            d.set(Int(previous.keyCode), forKey: Self.keyCodeKey)
            d.set(Int(previous.modifiers), forKey: Self.modifiersKey)
        } else {
            d.removeObject(forKey: Self.keyCodeKey)
            d.removeObject(forKey: Self.modifiersKey)
        }
        d.set(wasEnabled, forKey: Self.enabledKey)
        refreshRegistration()
        return false
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        refreshRegistration()
    }

    enum Reason: String {
        case hotkey = "keyboard shortcut"
        case controllerHold = "controller button held"
        case binding = "a binding"
        case menu = "the menu"
        /// Siri, a shortcut, Spotlight or a Voice Control command (App Intents).
        case intent = "Siri or a shortcut"
    }

    /// Stop everything, in the order that matters: halt the engine first so
    /// nothing is re-pressed on the next frame, then let go of every key,
    /// button, and note we are holding, then put the cursor back.
    func stop(reason: Reason) {
        let work = {
            // 1. Engine and preset. Observers run synchronously on this
            //    thread, so the poll loop is stopped before we release.
            NotificationCenter.default.post(name: Self.stoppedNotification,
                                            object: nil,
                                            userInfo: ["reason": reason.rawValue])
            // Heard and spoken, so a stop is never silent; from the
            // controller, also how to start again. Shown as well, for
            // someone who hears neither. The line is worked out here, after
            // the observers set lastStopStoppedSomething: read before the
            // hop to main, a stop from another thread spoke the last stop's.
            let said: String
            if reason == .controllerHold {
                said = String(localized: "Stopped by the controller hold. Hold it again to start the preset back up.")
            } else if self.controllerHoldEnabled, self.lastStopStoppedSomething {
                said = String(localized: "Emergency stop. Everything stopped. Holding the controller stop starts the preset again.")
            } else {
                said = String(localized: "Emergency stop. Everything stopped.")
            }
            DispatchQueue.main.async {
                #if DEBUG
                let quiet = TestCapture.active
                if quiet { TestCapture.note("stop sound \(reason)") }
                #else
                let quiet = false
                #endif
                if !quiet { NSSound(named: "Funk")?.play() }
                AccessibilityNotification.Announcement(said).post()
                MainActor.assumeIsolated { StatusHUD.shared.show(said) }
            }
            // 2. Let go of everything we are holding down, including the
            //    controller's motors and any light this app is holding: a
            //    stop that leaves a pad buzzing is not a stop.
            InputSimulator.shared.releaseAll()
            MIDIService.shared.releaseAllNotes()
            InProcessLightWriter.shared.stopMotors()
            MainActor.assumeIsolated { XInputUSBService.shared.stopMotors(); RawHIDGamepadService.shared.stopSteamController2026Rumble(); RawHIDGamepadService.shared.stopEightBitDoRumble() }
            MainActor.assumeIsolated { FeedbackService.shared.clearHapticEngines() }
            // A row's phrase stops too, so it does not talk over the stop.
            MainActor.assumeIsolated { FeedbackService.shared.stopSpeaking() }
            // A macro recording is not an output, but "everything stopped"
            // covers it: left running it would keep saying so in the sheet
            // and keep the chord's modifiers as steps.
            MainActor.assumeIsolated { MacroRecorderService.shared.stopForEmergencyStop() }
            // 3. Give the pointer back. CursorGuardService is main-actor
            //    isolated and this block only ever runs on the main thread.
            MainActor.assumeIsolated {
                CursorGuardService.shared.clearPresetOverride()
                CursorGuardService.shared.forceShowCursor()
            }
            NSLog("InputConfig: emergency stop (\(reason.rawValue))")
            ActivityLog.shared.warning("Emergency stop", "Stopped everything: \(reason.rawValue)")
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// Per-preset activation shortcuts. Each preset that defines one gets a
/// system-wide chord that switches to it; pressing it again while that
/// preset is the active one stops it.
final class PresetHotKeyService: @unchecked Sendable {
    static let shared = PresetHotKeyService()

    /// Posted with the preset id in `object` when its chord is pressed.
    static let activateNotification = Notification.Name("InputConfig.ActivatePresetHotKey")

    private var tokens: [UUID: UInt32] = [:]
    /// Chords that could not be claimed, so Settings can say so.
    private(set) var failed: Set<UUID> = []
    /// The chord of every preset that has one, kept so a lost or failed
    /// one can be tried again without the library.
    private var specs: [UUID: HotKeySpec] = [:]
    private var activationObserver: NSObjectProtocol?

    private init() {}

    /// Re-register every preset chord. Called whenever the library changes.
    func sync(with presets: [Preset]) {
        watchActivation()
        for (_, token) in tokens { HotKeyCenter.shared.unregister(token) }
        tokens.removeAll()
        failed.removeAll()
        specs.removeAll()
        for preset in presets {
            guard let spec = preset.activateHotKey else { continue }
            specs[preset.id] = spec
            if !register(preset.id, spec: spec) { failed.insert(preset.id) }
        }
        EmergencyStopService.shared.reclaimShiftVariant(presets: presets)
    }

    /// One chord, taking the stop's Shift variant over when that is what
    /// blocks it. True when registered.
    private func register(_ id: UUID, spec: HotKeySpec) -> Bool {
        let action = {
            NotificationCenter.default.post(
                name: PresetHotKeyService.activateNotification, object: id)
        }
        if let token = HotKeyCenter.shared.register(
            keyCode: spec.keyCode, modifiers: spec.modifiers, action: action) {
            tokens[id] = token
            return true
        }
        if EmergencyStopService.shared.yieldShiftVariant(to: spec),
           let token = HotKeyCenter.shared.register(
            keyCode: spec.keyCode, modifiers: spec.modifiers, action: action) {
            tokens[id] = token
            return true
        }
        return false
    }

    /// Chords a recorder could not take back on resume: the presets they
    /// belonged to count as failed, as if sync had not claimed them, so the
    /// editor's warning is truthful instead of a chord that silently does
    /// nothing. Called by HotKeyCenter.resumeAll.
    func noteLost(tokens lost: Set<UInt32>) {
        for (id, token) in tokens where lost.contains(token) {
            tokens.removeValue(forKey: id)
            failed.insert(id)
        }
    }

    /// Another app may have let a chord go since: each failed one is tried
    /// again when this app comes to the front, once per activation.
    private func watchActivation() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.retryFailed()
        }
    }

    private func retryFailed() {
        guard !failed.isEmpty else { return }
        for id in failed {
            guard let spec = specs[id], register(id, spec: spec) else { continue }
            failed.remove(id)
        }
        EmergencyStopService.shared.reclaimShiftVariant(specs: Array(specs.values))
    }

    /// True when two presets ask for the same chord, or one collides with
    /// the emergency stop, so the editor can warn instead of failing silently.
    /// The stop's chord counts even while its switch is off, so turning it
    /// back on cannot find a preset sitting on it.
    static func conflicts(for spec: HotKeySpec, excluding presetID: UUID?,
                          in presets: [Preset]) -> Bool {
        if EmergencyStopService.shared.spec == spec { return true }
        if GlobalHotKeyService.shared.isEnabled, spec == GlobalHotKeyService.spec { return true }
        return presets.contains { $0.id != presetID && $0.activateHotKey == spec }
    }
}

/// The system-wide "toggle the most recent preset" chord. Unchanged in
/// behavior; it now goes through HotKeyCenter so it only fires for its own
/// chord rather than for every hot key the app registers.
final class GlobalHotKeyService: @unchecked Sendable {
    static let shared = GlobalHotKeyService()
    static let toggleNotification = Notification.Name("InputConfig.ToggleRecentPreset")
    /// UserDefaults key shared by Settings (the toggle) and AppState (boot).
    static let enabledDefaultsKey = "InputConfig.globalHotkeyEnabled"

    private var token: UInt32?
    private(set) var isEnabled = false

    /// Each press of the shortcut, numbered. Two listeners (the main window
    /// and the menu bar) can both hear one press; only the first to claim it
    /// acts. With the app hidden, both toggled, so the preset went on and
    /// straight back off. Main thread only.
    nonisolated(unsafe) static var pressSerial = 0
    nonisolated(unsafe) private static var claimedSerial = 0

    /// True for the first listener to ask about this press.
    static func claim(_ note: Notification) -> Bool {
        let serial = (note.object as? NSNumber)?.intValue ?? 0
        guard serial == 0 || serial != claimedSerial else { return false }
        claimedSerial = serial
        return true
    }

    /// Human-readable chord, shown in Settings, with the key named by the
    /// keyboard layout (the P key types L on Dvorak).
    var shortcutDescription: String {
        String(localized: "Control + Option + Command + \(HotKeySpec.keyName(for: Self.spec.keyCode))")
    }
    /// The fixed chord, so the emergency stop recorder can refuse it.
    static let spec = HotKeySpec(keyCode: UInt32(kVK_ANSI_P),
                                 modifiers: UInt32(controlKey | optionKey | cmdKey))

    private init() {}

    /// Returns false when registration fails (typically because another app
    /// owns the chord) so callers can keep their on/off UI truthful.
    @discardableResult
    func enable() -> Bool {
        guard !isEnabled else { return true }
        guard let t = HotKeyCenter.shared.register(
            keyCode: Self.spec.keyCode,
            modifiers: Self.spec.modifiers,
            action: {
                GlobalHotKeyService.pressSerial &+= 1
                NotificationCenter.default.post(
                    name: GlobalHotKeyService.toggleNotification,
                    object: NSNumber(value: GlobalHotKeyService.pressSerial))
            }) else { return false }
        token = t
        isEnabled = true
        return true
    }

    func disable() {
        if let t = token { HotKeyCenter.shared.unregister(t); token = nil }
        isEnabled = false
    }

    /// Apply a desired on/off state and persist it.
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledDefaultsKey)
        if on { enable() } else { disable() }
    }
}

/// Scroll direction and Smooth scrolling for the mouse wheel itself, while
/// a preset that asks for them runs, and the direction of a trackpad or
/// Magic Mouse when the preset includes them. Its own tap on its own thread, so
/// a busy main thread never holds up anyone's scrolling, and appended last
/// so the app's listening tap still sees the wheel as it was turned.
final class MouseWheelShaper: @unchecked Sendable {
    static let shared = MouseWheelShaper()
    private let lock = NSLock()
    private var reverseVertical = false
    private var reverseHorizontal = false
    /// Which devices the direction applies to: a notched wheel, and a
    /// trackpad or Magic Mouse (continuous scrolling, momentum included).
    private var flipsWheel = false
    private var flipsTrackpad = false
    /// Scroll speed for each, 1 as it comes.
    private var wheelSpeed = 1.0
    private var trackpadSpeed = 1.0
    /// Lines left over from a scaled notch, per axis; tap thread only.
    private var lineCarry: (x: Double, y: Double) = (0, 0)
    /// Points left over from a scaled trackpad or Magic Mouse scroll, per
    /// axis, until the fingers lift; tap thread only.
    private var pointCarry: (x: Double, y: Double) = (0, 0)
    private var smooth = false
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    /// Wanted: set at once, before the thread has its tap, so a second
    /// configure neither starts another thread nor misses a removal.
    private var active = false
    /// InputConfig is the app in front: its own windows scroll as the
    /// person set them, so the editor does not scroll backwards while a
    /// preset with Reverse is tuned. Set from the engine's app observer;
    /// the tap thread never asks NSWorkspace.
    private var selfInFront = false
    /// The running preset is held back: every scroll passes as it came.
    private var passing = false
    /// A refused tap is logged once, until one is made again.
    private var failureLogged = false
    /// The tap is turned off here on purpose while every scroll would pass
    /// anyway (`passing` or `selfInFront`): the window server then stops
    /// sending each scroll to the tap thread and waiting for it to come back
    /// untouched, 60 to 120 round trips a second while a trackpad scrolls.
    /// The tap and its thread stay, as they do for `passing`. Not to be read
    /// as Accessibility revoked, and not turned back on after a timeout.
    private var disabledOnPurpose = false
    /// Serializes turning the tap on and off, so the last change made is
    /// the one that holds. Never taken by the tap's callback.
    private let enableLock = NSLock()

    private init() {}

    func setSelfInFront(_ front: Bool) {
        lock.lock(); selfInFront = front; lock.unlock()
        applyTapEnabled()
    }

    #if DEBUG
    /// Tests only: whether a tap is held, whether the system has it on, and
    /// whether it was turned off here on purpose; and the app-in-front flag.
    var debugTapState: (present: Bool, enabled: Bool, offOnPurpose: Bool, selfInFront: Bool) {
        lock.lock()
        let tap = self.tap, off = disabledOnPurpose, front = selfInFront
        lock.unlock()
        guard let tap else { return (false, false, off, front) }
        return (true, CGEvent.tapIsEnabled(tap: tap), off, front)
    }
    #endif

    /// Turns the tap off while it would only pass scrolls and on again when
    /// it shapes them. The callback still checks `passing` and
    /// `selfInFront`, so a tap left on by a race only costs what it did.
    private func applyTapEnabled() {
        enableLock.lock(); defer { enableLock.unlock() }
        lock.lock()
        guard let tap else { lock.unlock(); return }
        // InputConfig in front no longer turns the shaping off: a speed or
        // direction set in the editor works at once, not only after another
        // app comes to the front.
        let off = passing
        let change = off != disabledOnPurpose
        disabledOnPurpose = off
        lock.unlock()
        if change { CGEvent.tapEnable(tap: tap, enable: !off) }
    }

    /// `passing` holds the shaping back with the tap kept: the preset is
    /// suspended or paused (an unlisted app in front, the lock screen, a
    /// Scan), and removing the tap and its thread on each such edge cost a
    /// thread per app switch and let a notch through unshaped meanwhile.
    func configure(reverseVertical: Bool, reverseHorizontal: Bool, wheel: Bool, trackpad: Bool, smooth: Bool,
                   wheelSpeed: Double = 1, trackpadSpeed: Double = 1, passing: Bool = false) {
        lock.lock()
        self.passing = passing
        self.reverseVertical = reverseVertical
        self.reverseHorizontal = reverseHorizontal
        flipsWheel = wheel
        flipsTrackpad = trackpad
        self.smooth = smooth
        self.wheelSpeed = wheelSpeed
        self.trackpadSpeed = trackpadSpeed
        let wanted = ((reverseVertical || reverseHorizontal) && (wheel || trackpad)) || smooth
            || wheelSpeed != 1 || trackpadSpeed != 1
        let was = active
        active = wanted
        lock.unlock()
        if wanted && !was { remove(); install(); return }
        if !wanted { if was { remove() }; return }
        // Kept: on or off as the preset is held back or not. Then a tap
        // macOS turned off (Accessibility revoked) counts as absent and is
        // made again; one turned off here on purpose does not.
        applyTapEnabled()
        lock.lock()
        let tap = self.tap, offOnPurpose = disabledOnPurpose
        lock.unlock()
        if let tap, !offOnPurpose, !CGEvent.tapIsEnabled(tap: tap) { remove(); install() }
    }

    private func install() {
        let thread = Thread { [weak self] in
            guard let self else { return }
            let callback: CGEventTapCallBack = { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                return Unmanaged<MouseWheelShaper>.fromOpaque(info).takeUnretainedValue().handle(type, event)
            }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                              options: .defaultTap,
                                              eventsOfInterest: 1 << CGEventType.scrollWheel.rawValue,
                                              callback: callback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque())
            else {
                // No Accessibility, or the system refused an active tap:
                // not wanted any more, so the next configure tries again.
                // Unless another thread already holds a working tap, which
                // the next configure must still be able to remove.
                self.lock.lock()
                if self.tap == nil { self.active = false }
                let firstFailure = !self.failureLogged
                self.failureLogged = true
                self.lock.unlock()
                if firstFailure {
                    ActivityLog.shared.warning("Scrolling", "The mouse wheel cannot be shaped: the event tap could not be created; check Accessibility in System Settings")
                }
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.lock.lock()
            // Turned off again while this thread was starting, or turned
            // off and on so another thread started too: the first to get
            // here keeps its tap and the other lets go of its own.
            guard self.active, self.tap == nil else {
                self.lock.unlock()
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                return
            }
            self.tap = tap
            self.runLoop = loop
            self.failureLogged = false
            self.disabledOnPurpose = false
            // A fraction left from an earlier speed starts over.
            self.lineCarry = (0, 0)
            self.pointCarry = (0, 0)
            self.lock.unlock()
            // Made while held back: off until the preset shapes again.
            self.applyTapEnabled()
            CFRunLoopRun()
        }
        thread.name = "InputConfig.MouseWheel"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func remove() {
        lock.lock()
        let tap = self.tap, loop = runLoop
        self.tap = nil
        runLoop = nil
        disabledOnPurpose = false
        lock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let loop { CFRunLoopStop(loop) }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock(); let tap = self.tap, offOnPurpose = disabledOnPurpose; lock.unlock()
            // Not while turned off on purpose: it would only pass scrolls.
            if let tap, !offOnPurpose { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .scrollWheel,
              event.getIntegerValueField(.eventSourceUserData) != InputSimulator.ownEventMarker
        else { return Unmanaged.passUnretained(event) }
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        lock.lock()
        if passing { lock.unlock(); return Unmanaged.passUnretained(event) }
        let flips = continuous ? flipsTrackpad : flipsWheel
        let speed = continuous ? trackpadSpeed : wheelSpeed
        let kY = (flips && reverseVertical ? -1 : 1) * speed
        let kX = (flips && reverseHorizontal ? -1 : 1) * speed
        // A trackpad already glides; only a notched wheel is smoothed.
        let glide = smooth && !continuous
        lock.unlock()
        // With a modifier held the wheel zooms or scrolls sideways in many
        // apps; the glide's events would lose the key, so it goes as is.
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        if glide, event.flags.intersection(modifiers).isEmpty {
            func pixels(line: CGEventField, point: CGEventField) -> Double {
                let l = Double(event.getIntegerValueField(line))
                let p = Double(event.getIntegerValueField(point))
                // The point delta carries the wheel's acceleration; a notch
                // of 10 points glides as far as a line.
                let fast = p * 4
                return abs(fast) > abs(l * 40) ? fast : l * 40
            }
            let y = pixels(line: .scrollWheelEventDeltaAxis1, point: .scrollWheelEventPointDeltaAxis1)
            let x = pixels(line: .scrollWheelEventDeltaAxis2, point: .scrollWheelEventPointDeltaAxis2)
            if InputSimulator.shared.glideWheel(x: x * kX, y: y * kY) { return nil }
        }
        if kY != 1 { Self.scale(event, by: kY, carry: &lineCarry.y, points: &pointCarry.y, continuous: continuous, line: .scrollWheelEventDeltaAxis1, point: .scrollWheelEventPointDeltaAxis1, fixed: .scrollWheelEventFixedPtDeltaAxis1) }
        if kX != 1 { Self.scale(event, by: kX, carry: &lineCarry.x, points: &pointCarry.x, continuous: continuous, line: .scrollWheelEventDeltaAxis2, point: .scrollWheelEventPointDeltaAxis2, fixed: .scrollWheelEventFixedPtDeltaAxis2) }
        // The fingers lifted, or the coasting after them ran out (scroll
        // phase 4 ended or 8 canceled, momentum phase 3 end): the next
        // scroll starts with nothing owed.
        if continuous, Self.scrollEnded(phase: event.getIntegerValueField(.scrollWheelEventScrollPhase),
                                        momentum: event.getIntegerValueField(.scrollWheelEventMomentumPhase)) {
            pointCarry = (0, 0)
        }
        return Unmanaged.passUnretained(event)
    }

    /// Pure, for the bench: one event's point delta at a speed, the
    /// fraction kept in `carry` for the next event. A slow finger sends a
    /// point or two an event, and each rounded on its own came out as all
    /// or nothing, so the distance did not follow the speed.
    static func carriedPoints(_ points: Int64, by k: Double, carry: inout Double) -> Int64 {
        let scaled = Double(points) * k + carry
        let whole = scaled.rounded()
        carry = scaled - whole
        return Int64(max(-100_000, min(100_000, whole)))
    }

    /// Pure, for the bench: this event closes a trackpad or Magic Mouse
    /// scroll (CGScrollPhase ended or canceled, CGMomentumScrollPhase end).
    static func scrollEnded(phase: Int64, momentum: Int64) -> Bool {
        phase == 4 || phase == 8 || momentum == 3
    }

    /// Flips and speeds up or slows down one axis. All three readings
    /// first: writing the line delta makes macOS work the point delta out
    /// again, so a point flipped after it came back pointing the old way.
    /// Whole lines only, the rest carried, so a slowed notch still adds up;
    /// and whole points with the rest carried for a trackpad or Magic
    /// Mouse (`continuous`; a notched wheel rounds each event as before).
    private static func scale(_ event: CGEvent, by k: Double, carry: inout Double, points: inout Double, continuous: Bool,
                              line: CGEventField, point: CGEventField, fixed: CGEventField) {
        let l = event.getIntegerValueField(line)
        let p = event.getIntegerValueField(point)
        let f = event.getDoubleValueField(fixed)
        let lines = Double(l) * k + carry
        let whole = lines.rounded(.towardZero)
        carry = l == 0 ? carry : lines - whole
        event.setIntegerValueField(line, value: Int64(max(-10_000, min(10_000, whole))))
        event.setDoubleValueField(fixed, value: f * k)
        if continuous {
            event.setIntegerValueField(point, value: carriedPoints(p, by: k, carry: &points))
        } else {
            event.setIntegerValueField(point, value: Int64(max(-100_000, min(100_000, (Double(p) * k).rounded()))))
        }
    }
}

#else

// iOS stub - input simulation not available
final class InputSimulator: @unchecked Sendable {
    nonisolated(unsafe) static let shared = InputSimulator()

    func keyDown(_ hidCode: Int, chord: [Int]? = nil, owner: String = "", repeats: Bool = false) {}
    func keyUp(_ hidCode: Int, owner: String = "") {}
    func mouseButtonDown(_ button: Int, owner: String = "", singleClick: Bool = false) {}
    func mouseButtonUp(_ button: Int, owner: String = "") {}
    func moveMouse(deltaX: Int, deltaY: Int) {}
    func scrollWheel(deltaX: Int32, deltaY: Int32) {}
    func scrollWheelStep(axis: MouseAxis, direction: MouseDirection, lines: Int = 1) {}
    func setScrollStyle(reverseVertical: Bool, reverseHorizontal: Bool, glideMs: Double?) {}
    func releaseAll() {}
    static let outputsForcedReleaseNotification = Notification.Name("InputConfig.OutputsForcedRelease")
    func releaseAllKeepingOwnRecord() {}
    func releaseOwnPostedLeftovers() {}
    func forgetHeldPointerState() {}
    func releaseLeftoversFromLastRun() {}
    func clearOwnModifierChanges() {}
    func releaseOwners(withPrefix prefix: String) {}
    func ownDeviceModifierBits() -> UInt { 0 }
    func ownModifierBitsSnapshot() -> UInt { 0 }

}

@MainActor
final class AccessibilityPermissionService: ObservableObject {
    static let shared = AccessibilityPermissionService()
    @Published private(set) var isTrusted: Bool = true
    nonisolated static let usesProtectionOverride = false
    nonisolated static var logPaneName: String { "Accessibility" }
    nonisolated static var paneTitle: String { "Accessibility" }
    var paneName: String { "Accessibility" }
    var overrideButtonName: String { "" }
    var chooseAppsButtonName: String { "" }
    var okButtonName: String { "" }
    var allowButtonName: String { "" }
    func refresh() {}
    func requestAccess() {}
    func openSystemSettings() {}
    var openingSettings: Bool { false }
    func prepareSystemSettings() {}
    static func openInFront(_ url: URL, fallback: URL? = nil) {}
    static func bringAppToFront() {}
    func startPolling() {}
}

#endif

// MARK: - System Volume

/// Sets the Mac's output volume to an absolute level, so a continuous
/// input (a MIDI knob, the pitch wheel, aftertouch, a controller trigger)
/// can act as a hardware volume fader: position equals level, 1-to-1.
/// This is different from the volume KEYS, which only nudge in steps.
///
/// Talks to CoreAudio's default output device directly. The device is
/// re-resolved when the default changes (AirPods connect, display audio,
/// etc.), and writes are suppressed below a small epsilon so a resting
/// knob costs nothing.
final class SystemVolumeService: @unchecked Sendable {
    static let shared = SystemVolumeService()

    private let lock = NSLock()
    private var cachedDevice: AudioObjectID = kAudioObjectUnknown
    private var lastSet: Float = -1

    private init() {
        // Refresh the cached device whenever the system default changes.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock()
            self.cachedDevice = kAudioObjectUnknown
            // lastSet stays: cleared, a fader at rest wrote its position to
            // the new device (AirPods at full volume) with nobody touching it.
            self.lock.unlock()
        }
    }

    private func defaultOutputDevice() -> AudioObjectID {
        if cachedDevice != kAudioObjectUnknown { return cachedDevice }
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        if status == noErr { cachedDevice = device }
        return device
    }

    /// Set the output volume to `level` (0...1). Cheap to call every poll
    /// frame: identical or near-identical levels are dropped before any
    /// CoreAudio traffic happens.
    func setVolume(_ level: Float) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("volume \(level)"); return }
        #endif
        let clamped = max(0, min(1, level))
        lock.lock()
        if abs(clamped - lastSet) < 0.004 { lock.unlock(); return }
        let rising = lastSet >= 0 && clamped > lastSet
        lastSet = clamped
        let device = defaultOutputDevice()
        lock.unlock()
        guard device != kAudioObjectUnknown else { return }

        // Turned up out of mute, as the volume key does: the level rose in
        // the menu bar and nothing was heard.
        if rising {
            var mute = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                                  mElement: kAudioObjectPropertyElementMain)
            var off: UInt32 = 0
            if AudioObjectHasProperty(device, &mute) {
                AudioObjectSetPropertyData(device, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
            }
        }
        var value = clamped
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return }
        AudioObjectSetPropertyData(device, &address, 0, nil,
                                   UInt32(MemoryLayout<Float>.size), &value)
    }
}


// MARK: - System actions

/// Executes .systemAction outputs: volume nudges and mute (CoreAudio),
/// media and brightness keys (system-defined aux-key events), Mac
/// shortcuts (Mission Control, Launchpad, Spotlight, lock screen,
/// screenshot), and automation (Siri Shortcuts, opening apps and URLs).
/// The Accessibility outputs (VoiceOver, Zoom, the Accessibility Keyboard,
/// Voice Control and the rest). macOS lets another app turn these on or off
/// only through Apple's own Set <feature> actions in Shortcuts, so the app
/// carries one shortcut, `name` (in its resources), with one of those actions
/// for each feature, chosen by the word the app passes in, and has the
/// Shortcuts app run it. Run by `shortcuts run` under this app's sandbox, a
/// toggle turns a feature on but never off; run by the Shortcuts app through
/// its URL, it toggles both ways.
enum AccessibilityShortcut {
    static let name = "InputConfig Accessibility"

    /// Whether the person's Shortcuts library has the shortcut, read fresh
    /// each time from `shortcuts list` (about a tenth of a second), so a
    /// shortcut deleted in Shortcuts is missed at once. Never on the main
    /// thread.
    static func isInstalled() -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        task.arguments = ["list"]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline).contains { $0 == name }
    }

    /// An output's press: turns its feature on if it is off and off if it is
    /// on, or asks for the shortcut when it is not added yet.
    static func toggle(_ kind: SystemActionKind) {
        guard let word = kind.shortcutWord else { return }
        #if DEBUG
        if TestCapture.active { TestCapture.note("accessibility \(word)"); return }
        #endif
        DispatchQueue.global(qos: .userInitiated).async {
            let installed = isInstalled()
            DispatchQueue.main.async { installed ? run(word) : offerToAdd() }
        }
    }

    /// Through the Shortcuts app's URL, without bringing Shortcuts forward:
    /// the app in front stays in front.
    private static func run(_ word: String) {
        var parts = URLComponents(string: "shortcuts://run-shortcut")
        parts?.queryItems = [URLQueryItem(name: "name", value: name),
                             URLQueryItem(name: "input", value: "text"),
                             URLQueryItem(name: "text", value: word)]
        guard let url = parts?.url else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(url, configuration: config) { _, error in
            if let error {
                ActivityLog.shared.warning("Outputs", "Could not run the InputConfig Accessibility shortcut: \(error.localizedDescription)")
            }
        }
    }

    /// Opens the shortcut in Shortcuts, to see it or delete it there (an app
    /// cannot delete a shortcut itself).
    static func show() {
        var parts = URLComponents(string: "shortcuts://open-shortcut")
        parts?.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = parts?.url else { return }
        NSWorkspace.shared.open(url)
    }

    /// Opens the shortcut the app carries, and Shortcuts asks to add it.
    static func offerToAdd() {
        guard let file = Bundle.main.url(forResource: name, withExtension: "shortcut") else {
            ActivityLog.shared.warning("Outputs", "The InputConfig Accessibility shortcut is missing from the app")
            return
        }
        ActivityLog.shared.info("Outputs", "Shortcuts asks to add InputConfig Accessibility, the shortcut the Accessibility outputs run")
        NSWorkspace.shared.open(file)
    }

    /// When such an output is picked in the editor: asks for the shortcut
    /// once, if the library does not have it yet.
    static func offerIfMissing(for kind: SystemActionKind) {
        guard kind.shortcutWord != nil else { return }
        #if DEBUG
        if TestCapture.active { return }
        #endif
        DispatchQueue.global(qos: .userInitiated).async {
            if !isInstalled() { DispatchQueue.main.async { offerToAdd() } }
        }
    }
}

/// Everything here is App Sandbox safe.
/// The Shortcuts and Applications lists, kept ready so a menu never has to
/// wait for them. Refreshed in the background when an editor row appears.
@MainActor
final class SystemListsCache: ObservableObject {
    static let shared = SystemListsCache()
    @Published fileprivate(set) var shortcuts: [String] = []
    @Published fileprivate(set) var apps: [String] = []
    fileprivate var loading = false
    fileprivate var loadedAt = Date.distantPast

    private init() {}

    func refreshIfStale() {
        guard !loading, Date().timeIntervalSince(loadedAt) > 30 else { return }
        loading = true
        SystemActionService.shared.loadLists { shortcuts, apps in
            MainActor.assumeIsolated {
                let cache = SystemListsCache.shared
                // Only on a change: each publish redraws every chooser.
                if cache.shortcuts != shortcuts { cache.shortcuts = shortcuts }
                if cache.apps != apps { cache.apps = apps }
                cache.loadedAt = Date()
                cache.loading = false
            }
        }
    }
}

final class SystemActionService: @unchecked Sendable {
    static let shared = SystemActionService()
    private init() {}

    /// How far one Volume Up / Down press moves, matching the keyboard's
    /// sixteen steps from silent to full.
    private let volumeStep: Float = 1.0 / 16.0

    /// The release half of the kinds that act while held: the microphone
    /// goes back to how the press found the row's purpose, muted after On
    /// While Held and live after Muted While Held.
    func letGo(_ kind: SystemActionKind, parameter: String?) {
        switch kind {
        case .microphoneOnWhileHeld: MicrophoneSwitch.set(muted: true, parameter)
        case .microphoneMutedWhileHeld: MicrophoneSwitch.set(muted: false, parameter)
        default: break
        }
    }

    func perform(_ kind: SystemActionKind, parameter: String?) {
        switch kind {
        case .volumeUp: nudgeVolume(by: volumeStep)
        case .volumeDown: nudgeVolume(by: -volumeStep)
        case .muteToggle: toggleMute()
        case .microphoneToggle: MicrophoneSwitch.toggle(parameter)
        case .microphoneOnWhileHeld: MicrophoneSwitch.set(muted: false, parameter)
        case .microphoneMutedWhileHeld: MicrophoneSwitch.set(muted: true, parameter)
        case .playPause: postAuxKey(16)      // NX_KEYTYPE_PLAY
        case .nextTrack: postAuxKey(19)      // NX_KEYTYPE_FAST
        case .previousTrack: postAuxKey(20)  // NX_KEYTYPE_REWIND
        case .brightnessUp: postAuxKey(2)    // NX_KEYTYPE_BRIGHTNESS_UP
        case .brightnessDown: postAuxKey(3)  // NX_KEYTYPE_BRIGHTNESS_DOWN
        case .keyboardBrightnessUp: postAuxKey(21)    // NX_KEYTYPE_ILLUMINATION_UP
        case .keyboardBrightnessDown: postAuxKey(22)  // NX_KEYTYPE_ILLUMINATION_DOWN
        case .startDictation:
            startDictation()
        case .speakSelection:
            postCombo(keyCode: 53, flags: .maskAlternate)                 // Option+Esc
        case .accessibilityKeyboard, .zoomToggle, .voiceOver, .hoverText, .hoverTyping, .increaseContrast, .reduceTransparency, .reduceMotion, .smartInvert, .classicInvert, .colorFilters, .motionCues, .audioDescriptions, .voiceControl, .switchControl, .headPointer, .mouseKeys, .stickyKeys, .slowKeys, .fullKeyboardAccess, .alternatePointer, .liveCaptions, .monoAudio, .backgroundSounds, .captions, .liveSpeech:
            AccessibilityShortcut.toggle(kind)
        case .zoomIn:
            postCombo(keyCode: 24, flags: [.maskAlternate, .maskCommand]) // Option+Cmd+=
        case .zoomOut:
            postCombo(keyCode: 27, flags: [.maskAlternate, .maskCommand]) // Option+Cmd+-
        case .missionControl:
            openSystemApp("Mission Control")
        case .launchpad:
            openLaunchpad()
        case .spotlight:
            postCombo(keyCode: 49, flags: .maskCommand)            // Cmd+Space
        case .lockScreen:
            // Ctrl+Cmd+Q, where Q is wherever the current layout puts it
            // (the A key on AZERTY); macOS matches the shortcut by letter.
            postCombo(keyCode: CGKeyCode(Self.virtualKey(typing: "q", command: true) ?? 12), flags: [.maskControl, .maskCommand])
        case .screenshotMenu:
            postCombo(keyCode: 23, flags: [.maskCommand, .maskShift])    // Cmd+Shift+5
        case .runShortcut:
            // Trimmed, as Open URL is: a name typed with a space around it
            // matched nothing.
            let name = (parameter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { runShortcut(named: name) }
        case .openApp:
            let target = (parameter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.isEmpty { openApp(target) }
        case .openURL:
            // Trimmed: a pasted link with a space around it opened nothing.
            let raw = (parameter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            #if DEBUG
            if TestCapture.active { TestCapture.note("open url \(raw)"); return }
            #endif
            // The log counts the link's characters rather than writing it out,
            // as the privacy policy says: a link can carry a token.
            if !raw.isEmpty, let url = URL(string: raw), Self.opensLink(url) {
                if !NSWorkspace.shared.open(url) {
                    ActivityLog.shared.warning("Outputs", "Open URL could not open a link (\(raw.count) characters)")
                }
            } else if !raw.isEmpty, let scheme = URL(string: raw)?.scheme, !scheme.isEmpty {
                ActivityLog.shared.warning("Outputs", "Open URL does not open \(scheme.lowercased()): links; use Open App or Run Shortcut for those")
            } else if !raw.isEmpty {
                ActivityLog.shared.warning("Outputs", "Open URL could not open a link (\(raw.count) characters); it needs a scheme such as https://")
            }
        }
    }

    /// Link schemes Open URL and a preset's launch link never open: they
    /// open a file or an app, run a Shortcut or a script, reach a network
    /// share or a remote machine, or place a call, with none of the
    /// confirmation those paths have elsewhere in the app. A preset file
    /// from someone else could bind one to a button. Web, mail and app deep
    /// links (steam://, spotify:, obsidian://) open as before.
    static let blockedLinkSchemes: Set<String> = [
        "file", "shortcuts", "javascript", "data", "applescript",
        "ssh", "vnc", "smb", "afp", "nfs", "ftp", "telnet",
        "tel", "sms", "facetime", "facetime-audio", "x-apple.systempreferences",
        // The same things under other names: a network share, a Shortcut
        // run, a call placed.
        "cifs", "nwnode", "workflow", "shortcuts-production",
        "facetime-group", "facetime-open-link", "system-call-controls",
        "x-man-page", "imessage", "im", "sms-private",
    ]

    /// Whether an Open URL output or a launch link may open this URL.
    static func opensLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return false }
        return !blockedLinkSchemes.contains(scheme)
    }

    /// The virtual key that types `character` on the current keyboard
    /// layout, or nil when the layout has no unmodified key for it.
    /// With `command`, the key that types it while Command is held, which
    /// is what a shortcut matches: "Dvorak - QWERTY Command" types Dvorak
    /// letters plain and QWERTY ones with Command, so the plain search sent
    /// Control Command X for Lock Screen. Falls back to the plain search.
    static func virtualKey(typing character: Character, command: Bool) -> Int? {
        if command, let code = virtualKey(typing: character, modifierState: UInt32((cmdKey >> 8) & 0xFF)) { return code }
        return virtualKey(typing: character)
    }

    static func virtualKey(typing character: Character) -> Int? {
        virtualKey(typing: character, modifierState: 0)
    }

    /// The key that types a character with no modifiers. A digit or a mark
    /// with no plain key on the layout (AZERTY's 1 is Shift &, its / is
    /// Shift :) goes to the keypad key that types it, checked against the
    /// layout, as 1.8's scan found it; a layout whose keypad types something
    /// else keeps the US position. Only for the setting that follows the
    /// layout, whose caption promises the character.
    static func plainVirtualKey(typing character: Character) -> Int? {
        if let key = virtualKey(typing: character) { return key }
        guard let keypad = keypadKeysByCharacter[character],
              self.character(forVirtualKey: keypad) == String(character) else { return nil }
        return keypad
    }

    private static let keypadKeysByCharacter: [Character: Int] = [
        "0": kVK_ANSI_Keypad0, "1": kVK_ANSI_Keypad1, "2": kVK_ANSI_Keypad2, "3": kVK_ANSI_Keypad3, "4": kVK_ANSI_Keypad4,
        "5": kVK_ANSI_Keypad5, "6": kVK_ANSI_Keypad6, "7": kVK_ANSI_Keypad7, "8": kVK_ANSI_Keypad8, "9": kVK_ANSI_Keypad9,
        "/": kVK_ANSI_KeypadDivide, "*": kVK_ANSI_KeypadMultiply, "-": kVK_ANSI_KeypadMinus, "+": kVK_ANSI_KeypadPlus,
        ".": kVK_ANSI_KeypadDecimal, "=": kVK_ANSI_KeypadEquals,
    ]

    /// What a key types on the current layout with no modifiers, or nil.
    static func character(forVirtualKey code: Int) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { buffer -> String? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeys: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                        &deadKeys, chars.count, &length, &chars)
            guard status == noErr, length > 0 else { return nil }
            let s = String(utf16CodeUnits: chars, count: length)
            return s.trimmingCharacters(in: .controlCharacters).isEmpty ? nil : s
        }
    }

    /// The keypad's virtual keys (65 to 92, and the JIS keypad comma, 95),
    /// which the layout scan never answers with.
    static let keypadKeys: Set<Int> = Set(65...92).union([95])

    private static func virtualKey(typing character: Character, modifierState: UInt32) -> Int? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        let target = String(character).lowercased()
        return data.withUnsafeBytes { buffer -> Int? in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            // The main block only. The keypad types digits and marks too,
            // and a mark sent there is a different key to every app and
            // game. No match here, so the caller keeps the US position, or
            // for a digit asks plainVirtualKey.
            for code in 0..<128 where !keypadKeys.contains(code) {
                var deadKeys: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), modifierState,
                                            UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                            &deadKeys, chars.count, &length, &chars)
                if status == noErr, length > 0,
                   String(utf16CodeUnits: chars, count: length).lowercased() == target {
                    return code
                }
            }
            return nil
        }
    }

    // MARK: Volume (CoreAudio, sandbox-safe)

    private func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    private func defaultOutputDevice() -> AudioObjectID {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                   &address, 0, nil, &size, &device)
        return device
    }

    private func nudgeVolume(by delta: Float) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("volume by \(delta)"); return }
        #endif
        let device = defaultOutputDevice()
        guard device != kAudioObjectUnknown else { return }
        var address = volumeAddress()
        guard AudioObjectHasProperty(device, &address) else { return }
        var current: Float = 0
        var size = UInt32(MemoryLayout<Float>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &current) == noErr else { return }
        var next = max(0, min(1, current + delta))
        AudioObjectSetPropertyData(device, &address, 0, nil,
                                   UInt32(MemoryLayout<Float>.size), &next)
        // Nudging out of silence should also unmute, like the keyboard key.
        if delta > 0 { setMuted(false) }
    }

    private func toggleMute() {
        #if DEBUG
        if TestCapture.active { TestCapture.note("mute toggle"); return }
        #endif
        let device = defaultOutputDevice()
        guard device != kAudioObjectUnknown else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr else { return }
        var next: UInt32 = muted == 0 ? 1 : 0
        AudioObjectSetPropertyData(device, &address, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &next)
    }

    private func setMuted(_ muted: Bool) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("mute \(muted)"); return }
        #endif
        let device = defaultOutputDevice()
        guard device != kAudioObjectUnknown else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return }
        var value: UInt32 = muted ? 1 : 0
        AudioObjectSetPropertyData(device, &address, 0, nil,
                                   UInt32(MemoryLayout<UInt32>.size), &value)
    }

    // MARK: Aux keys (media / brightness)

    /// Post a system-defined aux-key press + release (NX_KEYTYPE_*), the
    /// same events the keyboard's media row sends. Must run on a thread
    /// with an NSEvent-safe context, so hop to main.
    private func postAuxKey(_ keyType: Int32) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("aux key \(keyType)"); return }
        #endif
        DispatchQueue.main.async {
            for down in [true, false] {
                let flags: NSEvent.ModifierFlags = down ? [] : []
                let data1 = Int((Int32(keyType) << 16) | (down ? 0x0A00 : 0x0B00))
                guard let event = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8,
                    data1: data1,
                    data2: -1
                ), let cg = event.cgEvent else { continue }
                cg.setIntegerValueField(.eventSourceUserData,
                                        value: InputSimulator.ownEventMarker)
                InputSimulator.notePost(cg.type)
                cg.post(tap: .cghidEventTap)
            }
        }
    }

    // MARK: Key combos

    /// Post one full press + release of a keyboard combo, marked as our
    /// own so listen-only taps can filter it.
    /// Start or stop macOS dictation by pressing the dictation key itself.
    ///
    /// Measured from a physical F5 press on an Apple keyboard: the dictation
    /// key is NOT a HID consumer usage and NOT an NX special key. It is an
    /// ordinary key event with virtual keycode 176 carrying the Fn flag:
    ///
    ///     KEYDOWN virtualKeyCode=176 flags=0x800100
    ///
    /// so it can be posted like any other key. This works with Dictation's
    /// default shortcut (the microphone key), which means the user does not
    /// have to configure a custom shortcut first.
    private func startDictation() {
        #if DEBUG
        if TestCapture.active { TestCapture.note("dictation"); return }
        #endif
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source,
                                      virtualKey: Self.dictationKeyCode, keyDown: down) else { continue }
            event.flags = [.maskSecondaryFn, .maskNonCoalesced]
            event.setIntegerValueField(.eventSourceUserData,
                                       value: InputSimulator.ownEventMarker)
            InputSimulator.notePost(event.type)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Apple's virtual keycode for the dictation / microphone key (F5).
    static let dictationKeyCode: CGKeyCode = 176

    private func postCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("combo \(keyCode) \(flags.rawValue)"); return }
        #endif
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source,
                                      virtualKey: keyCode, keyDown: down) else { continue }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData,
                                       value: InputSimulator.ownEventMarker)
            InputSimulator.notePost(event.type)
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: Mac shortcuts

    /// Launchpad, or Apps on macOS 26 and later, where Launchpad.app is
    /// gone. Found by bundle id so the path does not matter; a miss is
    /// logged rather than silent.
    private func openLaunchpad() {
        #if DEBUG
        if TestCapture.active { TestCapture.note("launchpad"); return }
        #endif
        let ids = ["com.apple.apps.launcher", "com.apple.launchpad.launcher"]
        guard let url = ids.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first else {
            ActivityLog.shared.warning("Outputs", "Could not find Launchpad or Apps on this Mac")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    private func openSystemApp(_ name: String) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("open system \(name)"); return }
        #endif
        let url = URL(fileURLWithPath: "/System/Applications/\(name).app")
        NSWorkspace.shared.openApplication(at: url,
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: Automation

    /// Run a Siri Shortcut by name via the `shortcuts` CLI (silent, no UI).
    /// If the CLI is unavailable from the sandbox, fall back to the
    /// shortcuts:// URL scheme, which Shortcuts handles itself.
    private func runShortcut(named name: String) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("shortcut \(name)"); return }
        #endif
        // One run per shortcut name at a time: `shortcuts run` returns only
        // when the shortcut finishes, and one that shows a dialog waits for
        // the person, so a turbo or fast-tapped row would otherwise stack a
        // process (and a blocked thread) per pulse. A press that lands while
        // the last run is still going is dropped, not queued, and said once
        // per run.
        shortcutsLock.lock()
        if runningShortcuts.contains(name) {
            let say = warnedShortcuts.insert(name).inserted
            shortcutsLock.unlock()
            if say {
                // The name counted, not written out, as the privacy policy says.
                ActivityLog.shared.warning("Outputs", "A shortcut (name of \(name.count) characters) is still running; the press was skipped")
            }
            return
        }
        runningShortcuts.insert(name)
        shortcutsLock.unlock()
        // A thread of its own rather than a global queue worker, so a
        // shortcut sitting on a dialog does not hold one of GCD's few
        // workers away from the editor's lists and everything else.
        let thread = Thread {
            defer {
                self.shortcutsLock.lock()
                self.runningShortcuts.remove(name)
                self.warnedShortcuts.remove(name)
                self.shortcutsLock.unlock()
            }
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            task.arguments = ["run", name]
            task.standardOutput = FileHandle.nullDevice
            let errors = Pipe()
            task.standardError = errors
            do {
                try task.run()
                let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                task.waitUntilExit()
                if task.terminationStatus == 0 { return }
                // Fall back only when the tool could not reach Shortcuts. Not
                // judged from its error text, which is localized and varies:
                // if the tool can list this shortcut it reached Shortcuts,
                // so the shortcut ran and failed partway, and running it
                // again through the URL scheme would run it twice.
                if self.installedShortcuts().contains(name) {
                    let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    // The name counted, not written out, as the privacy policy says.
                    ActivityLog.shared.warning("Outputs", "A shortcut (name of \(name.count) characters) did not finish" + (detail.isEmpty ? "" : " (\(detail.count) characters of error text)"))
                    return
                }
                NSLog("[SystemAction] shortcuts run could not reach Shortcuts; falling back to URL scheme")
            } catch {
                NSLog("[SystemAction] shortcuts CLI unavailable (%@); falling back to URL scheme",
                      String(describing: error))
            }
            var comps = URLComponents(string: "shortcuts://run-shortcut")!
            comps.queryItems = [URLQueryItem(name: "name", value: name)]
            if let url = comps.url {
                // Run without stealing focus - the shortcut executes in the
                // background; the Shortcuts app stays wherever it was.
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(url, configuration: config)
                }
            }
        }
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Shortcut names with a `shortcuts run` still going, and those a
    /// skipped press has been logged for during that run. Under
    /// `shortcutsLock`.
    private var runningShortcuts = Set<String>()
    private var warnedShortcuts = Set<String>()

    /// The user's installed Shortcuts, for the picker in the binding
    /// editor. Cached for a few seconds so opening the menu twice doesn't
    /// spawn the CLI twice.
    private let shortcutsLock = NSLock()
    private var cachedShortcuts: [String] = []
    private var shortcutsFetchedAt: Date = .distantPast

    /// Applications the user can name in an Open App output: everything in
    /// the Applications folders plus whatever is running right now. Cached
    /// briefly because a menu asks for it on every open.
    private var cachedApps: [String] = []
    private var appsFetchedAt = Date.distantPast
    func installedApps() -> [String] {
        shortcutsLock.lock()
        let fresh = Date().timeIntervalSince(appsFetchedAt) < 30
        let cached = cachedApps
        shortcutsLock.unlock()
        if fresh, !cached.isEmpty { return cached }
        var names = Set<String>(Self.appBundlesByName().keys)
        for app in NSWorkspace.shared.runningApplications {
            if let n = app.localizedName, !n.isEmpty { names.insert(n) }
        }
        let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        shortcutsLock.lock()
        cachedApps = sorted
        appsFetchedAt = Date()
        shortcutsLock.unlock()
        return sorted
    }

    func installedShortcuts() -> [String] {
        shortcutsLock.lock()
        let fresh = Date().timeIntervalSince(shortcutsFetchedAt) < 10
        let cached = cachedShortcuts
        shortcutsLock.unlock()
        if fresh { return cached }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        task.arguments = ["list"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else { return cached }
            let names = text.split(separator: "\n").map(String.init)
                .filter { !$0.isEmpty }
            shortcutsLock.lock()
            cachedShortcuts = names
            shortcutsFetchedAt = Date()
            shortcutsLock.unlock()
            return names
        } catch {
            return cached
        }
    }

    /// Read the two lists off the main thread. Both are slow: the Shortcuts
    /// list runs `shortcuts list` as a subprocess, and the app list walks the
    /// Applications folders. Calling either while SwiftUI is building a menu
    /// blocked the main thread inside a view update and could re-enter it,
    /// which aborts the update outright. The menus read this cache instead.
    func loadLists(_ done: @escaping @Sendable ([String], [String]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let shortcuts = self.installedShortcuts()
            let apps = self.installedApps()
            DispatchQueue.main.async { done(shortcuts, apps) }
        }
    }

    /// The folders apps live in. The user's own Applications folder is
    /// found through the account's real home: NSHomeDirectory() is the
    /// sandbox container, where no apps are.
    private static var appDirectories: [String] {
        var dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities"]
        if let pw = getpwuid(getuid()), let home = pw.pointee.pw_dir {
            dirs.append(String(cString: home) + "/Applications")
        }
        return dirs
    }

    nonisolated(unsafe) private static var appBundleCache: (at: Date, map: [String: URL])?
    private static func cachedAppBundlesByName() -> [String: URL] {
        if let cache = appBundleCache, Date().timeIntervalSince(cache.at) < 60 { return cache.map }
        let map = appBundlesByName()
        appBundleCache = (Date(), map)
        return map
    }

    /// Every app bundle in those folders and one folder deeper (apps that
    /// install into a vendor folder), by name.
    private static func appBundlesByName() -> [String: URL] {
        var out: [String: URL] = [:]
        let fm = FileManager.default
        for dir in appDirectories {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items {
                let path = dir + "/" + item
                if item.hasSuffix(".app") {
                    let name = String(item.dropLast(4))
                    if out[name] == nil { out[name] = URL(fileURLWithPath: path) }
                } else if let inner = try? fm.contentsOfDirectory(atPath: path) {
                    for sub in inner where sub.hasSuffix(".app") {
                        let name = String(sub.dropLast(4))
                        if out[name] == nil { out[name] = URL(fileURLWithPath: path + "/" + sub) }
                    }
                }
            }
        }
        return out
    }

    private func openApp(_ target: String) {
        #if DEBUG
        if TestCapture.active { TestCapture.note("open app \(target)"); return }
        #endif
        let config = NSWorkspace.OpenConfiguration()
        let url: URL? = {
            if target.hasPrefix("/") { return URL(fileURLWithPath: target) }
            // The usual places first, one file check each, as 1.5 did; the
            // full folder scan runs on every press on the main thread, so it
            // is the fallback, and its result is kept for a minute.
            for dir in Self.appDirectories {
                let path = dir + "/" + target + ".app"
                if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
            }
            if let found = Self.cachedAppBundlesByName()[target] { return found }
            // A running app listed by its display name, which can differ
            // from its bundle's file name.
            if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == target }),
               let bundle = running.bundleURL { return bundle }
            // Last try: the string as a bundle identifier.
            return NSWorkspace.shared.urlForApplication(withBundleIdentifier: target)
        }()
        guard let url else {
            ActivityLog.shared.warning("Outputs", "Open App could not find the app (\(target.count) characters)")
            return
        }
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
}

/// Every write to a controller (light, rumble, mode and handshake reports)
/// goes through here, so a test run can never reach a real pad: the tests
/// run as their own process on the same Mac, and a test that set a light
/// fought the running app's color on the owner's DualSense (it flickered).
enum HIDWrite {
    @discardableResult
    static func setReport(_ device: IOHIDDevice, _ type: IOHIDReportType, _ id: CFIndex,
                          _ report: UnsafePointer<UInt8>, _ length: CFIndex) -> IOReturn {
        #if DEBUG
        if blocked {
            // Recorded, not sent: the bench and a replay read the ring instead.
            let bytes = Array(UnsafeBufferPointer(start: report, count: max(0, Int(length))))
            record(device, type, id, bytes)
            HIDCapture.traffic(device, "set", type, id, bytes, kIOReturnSuccess)
            return kIOReturnSuccess
        }
        let kr = IOHIDDeviceSetReport(device, type, id, report, length)
        if HIDCapture.target != nil {
            HIDCapture.traffic(device, "set", type, id, Array(UnsafeBufferPointer(start: report, count: max(0, Int(length)))), kr)
        }
        return kr
        #else
        return IOHIDDeviceSetReport(device, type, id, report, length)
        #endif
    }

    #if DEBUG
    typealias Record = (deviceDescription: String, type: UInt32, id: Int, bytes: [UInt8])
    static let ringCapacity = 256
    private static let recordLock = NSLock()
    nonisolated(unsafe) private static var ring: [Record] = []

    /// A test run or a replay session: nothing reaches a device.
    static var blocked: Bool { TestCapture.blocksDevices || RawHIDGamepadService.debugReplayActive }

    /// The last 256 reports that were swallowed, oldest first. A read that
    /// was swallowed is recorded too, with "get " before the description.
    static var recorded: [Record] {
        recordLock.lock(); defer { recordLock.unlock() }
        return ring
    }

    static func record(_ device: IOHIDDevice, _ type: IOHIDReportType, _ id: CFIndex, _ bytes: [UInt8],
                       prefix: String = "") {
        let entry: Record = (prefix + describe(device), type.rawValue, Int(id), bytes)
        recordLock.lock()
        ring.append(entry)
        if ring.count > ringCapacity { ring.removeFirst(ring.count - ringCapacity) }
        recordLock.unlock()
    }

    static func property(_ device: IOHIDDevice, _ key: String) -> Int32? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.int32Value
    }

    static func describe(_ device: IOHIDDevice) -> String {
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "?"
        let vid = property(device, kIOHIDVendorIDKey) ?? 0
        let pid = property(device, kIOHIDProductIDKey) ?? 0
        return String(format: "%04x:%04x %@", vid, pid, name)
    }
    #endif
}

/// The read twin of `HIDWrite`: every feature or input GetReport goes
/// through here so a replay or a test never asks a real device anything.
enum HIDRead {
    @discardableResult
    static func getReport(_ device: IOHIDDevice, _ type: IOHIDReportType, _ id: CFIndex,
                          _ buffer: UnsafeMutablePointer<UInt8>, _ length: inout CFIndex) -> IOReturn {
        #if DEBUG
        if HIDWrite.blocked {
            HIDWrite.record(device, type, id, [], prefix: "get ")
            HIDCapture.traffic(device, "get", type, id, [], kIOReturnNotResponding)
            return kIOReturnNotResponding
        }
        let kr = IOHIDDeviceGetReport(device, type, id, buffer, &length)
        let got = kr == kIOReturnSuccess ? Array(UnsafeBufferPointer(start: buffer, count: max(0, Int(length)))) : []
        HIDCapture.traffic(device, "get", type, id, got, kr)
        return kr
        #else
        return IOHIDDeviceGetReport(device, type, id, buffer, &length)
        #endif
    }
}

#if DEBUG
/// `post inputconfig.debug.hidcapture "<vid:pid|all> [seconds]"`: while a
/// target is set, HIDWrite and HIDRead append their traffic to the
/// container's tmp/hidcapture.txt as "<t_ms> <set|get> <type> <id> <hex> <kr>"
/// lines; the raw service and the device readers append input reports the
/// same way through `log`. Never compiled into Release.
enum HIDCapture {
    typealias Target = (vendorID: Int32?, productID: Int32?, until: Date)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _target: Target?
    nonisolated(unsafe) private static var startedAt = Date()
    static var url: URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hidcapture.txt") }

    static var target: Target? {
        get { lock.lock(); defer { lock.unlock() }; return _target }
        set { lock.lock(); _target = newValue; startedAt = Date(); lock.unlock() }
    }

    /// Milliseconds since the target was set, for the line prefix.
    static var elapsedMs: Int {
        lock.lock(); defer { lock.unlock() }
        return Int(Date().timeIntervalSince(startedAt) * 1000)
    }

    /// True while the target covers this device and has not expired.
    static func matches(vendorID: Int32?, productID: Int32?) -> Bool {
        guard let t = target else { return false }
        if Date() > t.until { return false }
        if let v = t.vendorID, v != vendorID { return false }
        if let p = t.productID, p != productID { return false }
        return true
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Appends one line (a newline is added) to tmp/hidcapture.txt.
    static func log(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    /// Starts a capture: truncates the file, writes the header, sets the target.
    static func start(vendorID: Int32?, productID: Int32?, seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        target = (vendorID, productID, until)
        lock.lock(); try? Data().write(to: url); lock.unlock()
        let who = vendorID.map { String(format: "%04x:%04x", $0, productID ?? 0) } ?? "all"
        log("# hidcapture target=\(who) seconds=\(Int(seconds)) started=\(ISO8601DateFormatter().string(from: Date()))")
        log("# line: <t_ms> <set|get|in> <type> <id hex> <bytes hex> [kr]")
    }

    static func traffic(_ device: IOHIDDevice, _ kind: String, _ type: IOHIDReportType, _ id: CFIndex,
                        _ bytes: [UInt8], _ kr: IOReturn) {
        guard target != nil else { return }
        let vid = HIDWrite.property(device, kIOHIDVendorIDKey)
        let pid = HIDWrite.property(device, kIOHIDProductIDKey)
        guard matches(vendorID: vid, productID: pid) else { return }
        log(String(format: "%ld %@ %u %02lx %@ kr=%08x", elapsedMs, kind, type.rawValue, Int(id), hex(bytes), UInt32(bitPattern: kr)))
    }
}
#endif

#if DEBUG
/// Tests only: while `active`, every output that would reach the Mac outside
/// the event sink (a pointer warp, hiding the cursor, the volume, opening an
/// app or a Shortcut, speech, MIDI) is written to `log` instead of done, so
/// the end-to-end tests run real presets through the real engine without
/// touching the Mac they run on. Never compiled into Release.
enum TestCapture {
    nonisolated(unsafe) static var active = false
    /// Any test run (the test script sets INPUTCONFIG_TESTS=1), or a harness
    /// that is capturing: no light, rumble or report reaches a real device.
    static let inTestRun = ProcessInfo.processInfo.environment["INPUTCONFIG_TESTS"] == "1"
        || ProcessInfo.processInfo.processName == "xctest"
    static var blocksDevices: Bool { active || inTestRun }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [String] = []

    static func note(_ entry: String) {
        lock.lock(); entries.append(entry); lock.unlock()
    }

    static var log: [String] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    static func clear() {
        lock.lock(); entries.removeAll(); lock.unlock()
    }
}
#endif
