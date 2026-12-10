import AppKit
import ObjectiveC

/// Skips `NSCursor.set` when the same cursor was set a moment ago.
///
/// While anything in a window moves (scrolling the editor, a live
/// visualizer), AppKit re-applies the cursor on every display cycle through
/// `NSHostingView.cursorUpdate`, and each `set` re-registers the cursor
/// with the window server. With customized pointer colors (Accessibility,
/// Display, Pointer) every registration also re-renders the pointer
/// images with their shadow, which measured about a quarter of the main
/// thread while the editor scrolled, at 120 Hz. Setting the cursor that is
/// already showing changes nothing on screen, so a repeat within a short
/// window is dropped; a different cursor, or the same one after the window
/// has passed or the app was reactivated, goes through as before.
///
/// While a list is moving (ScrollActivity) no set goes through at all: rows
/// with different cursors slide under a pointer that is not moving, and each
/// change was a registration, several milliseconds with a customized
/// pointer, in the middle of the scroll. The last cursor asked for is kept
/// and set once the list is still.
enum CursorSetThrottle {
    /// How long a repeat of the same cursor is treated as already showing.
    /// Short, so a pointer changed some way other than `set` (a resize
    /// edge, a drag) is put right within a tenth of a second.
    private static let window: TimeInterval = 0.1
    // Main thread only: AppKit sets cursors on the main thread. The
    // cursor itself is kept, not its address: a cursor freed within the
    // window and a new one made at the same address compared equal, and
    // the new one's first set was dropped.
    nonisolated(unsafe) private static var last: (cursor: NSCursor, at: TimeInterval)?
    nonisolated(unsafe) private static var installed = false
    /// The last cursor asked for while a list was moving.
    nonisolated(unsafe) private static var held: NSCursor?

    @MainActor static func install() {
        guard !installed,
              let original = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.set)),
              let replacement = class_getInstanceMethod(NSCursor.self, #selector(NSCursor.inputConfig_throttledSet))
        else { return }
        installed = true
        method_exchangeImplementations(original, replacement)
        ScrollActivity.shared.install()
        // Another app may have changed the pointer while this one was in
        // the background: the first set after coming back always applies.
        // So does the first after leaving it, or after a window resize,
        // whose edge cursors the system draws without `set`.
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSWindow.didEndLiveResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in last = nil }
        }
    }

    /// The list is still again: the cursor asked for while it moved is
    /// set, if the pointer is still over one of this app's windows. Over
    /// anything else the cursor is that app's to set.
    @MainActor static func listStopped() {
        guard let cursor = held else { return }
        held = nil
        last = nil
        let pointer = NSEvent.mouseLocation
        guard NSApp.isActive, NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(pointer) }) else { return }
        cursor.set()
    }

    /// True when this set can be dropped. Records the set otherwise.
    fileprivate static func shouldSkip(_ cursor: NSCursor) -> Bool {
        if ScrollActivity.holdingCursor {
            held = cursor
            return true
        }
        held = nil
        let now = ProcessInfo.processInfo.systemUptime
        if let last, last.cursor === cursor, now - last.at < window { return true }
        last = (cursor, now)
        return false
    }
}

extension NSCursor {
    /// Swapped with `set` by CursorSetThrottle.install, so calling it here
    /// runs the original `set`.
    @objc fileprivate func inputConfig_throttledSet() {
        if CursorSetThrottle.shouldSkip(self) { return }
        inputConfig_throttledSet()
    }
}


extension NSView {
    /// Swapped with `isMousePoint(_:in:)` by ScrollActivity.install, so
    /// calling it here runs the original. Not tied to the main actor: the
    /// answer for a call from any other thread is the original's.
    @objc nonisolated fileprivate func inputConfig_pointerInside(_ point: NSPoint, in rect: NSRect) -> Bool {
        if ScrollActivity.holdingPointer, Thread.isMainThread {
            nonisolated(unsafe) let view = self
            if MainActor.assumeIsolated({ ScrollActivity.shared.holdsPointer(of: view) }) { return false }
        }
        return inputConfig_pointerInside(point, in: rect)
    }
}

/// Whether a list is moving right now: some scroll view's content moved
/// within the last moment, by a gesture, its momentum, the keyboard or code.
/// While one moves, cursor sets wait (CursorSetThrottle), and so does
/// SwiftUI's look at what is under the pointer.
///
/// That look: whenever anything in a SwiftUI window moves, its host view
/// asks AppKit whether the pointer is inside it (`isMousePoint(_:in:)`)
/// and, when it is, works out again which of its views the pointer is over.
/// In the editor that is a walk over every row and every control in them
/// for each frame of a scroll, more than a quarter of the main thread at
/// 120 Hz, to find out which row slid under a pointer that is not moving.
/// While a list in the window moves, the host view's answer is "not
/// inside", so the walk is skipped, and when the list is still it gets one
/// pointer move at the place the pointer already is, which brings what is
/// highlighted up to date.
@MainActor
final class ScrollActivity {
    static let shared = ScrollActivity()

    /// True from a list's first movement until it has been still for
    /// `quiet`, or a mouse button goes down. Read on the main thread.
    nonisolated(unsafe) private(set) static var moving = false
    /// Whether cursor sets wait while a list moves.
    nonisolated(unsafe) private(set) static var holdingCursor = false
    /// Whether host views answer "not inside" while a list moves.
    nonisolated(unsafe) private(set) static var holdingPointer = false

    /// The window whose list is moving.
    private weak var movingWindow: NSWindow?
    /// The host views that asked for the pointer while the list moved.
    private let askedHosts = NSHashTable<NSView>.weakObjects()
    /// Whether a view class is one of SwiftUI's host views, kept by class.
    private var hostClasses: [ObjectIdentifier: Bool] = [:]

    /// How long a list must be still to count as stopped: longer than the
    /// gap between two frames of a slow scroll, short enough that the
    /// cursor is right again before a hand can aim a click.
    private static let quiet: TimeInterval = 0.12
    private var lastMove: TimeInterval = 0
    private var timer: Timer?
    private var installed = false
    #if DEBUG
    /// The scroll bench's switch: the cursor as it was before this type.
    nonisolated(unsafe) static var debugLeaveCursor = false
    /// The scroll bench's switch: host views answer as AppKit does.
    nonisolated(unsafe) static var debugLeavePointer = false
    /// How often a host view was told "not inside", and how many pointer
    /// moves were sent when a list stopped, since the bench last read them.
    nonisolated(unsafe) static var debugHeldAnswers = 0
    nonisolated(unsafe) static var debugRefreshes = 0
    #endif

    func install() {
        guard !installed else { return }
        installed = true
        if let original = class_getInstanceMethod(NSView.self, #selector(NSView.isMousePoint(_:in:))),
           let replacement = class_getInstanceMethod(NSView.self, #selector(NSView.inputConfig_pointerInside(_:in:))) {
            method_exchangeImplementations(original, replacement)
        }
        // Every scroll view's clip view posts this as its content moves.
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: nil) { note in
            guard note.object is NSClipView, Thread.isMainThread else { return }
            nonisolated(unsafe) let clip = note.object as? NSClipView
            MainActor.assumeIsolated { ScrollActivity.shared.moved(in: clip?.window) }
        }
        // A press is for what is under the pointer now: the list counts
        // as still from the press on, before the press is delivered.
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            ScrollActivity.shared.stop()
            return event
        }
    }

    /// Whether `view` is one of SwiftUI's host views (NSHostingView or a
    /// class made from it).
    func isHost(_ view: NSView) -> Bool {
        let type: AnyClass = Swift.type(of: view)
        if let known = hostClasses[ObjectIdentifier(type)] { return known }
        var isHost = false
        var current: AnyClass? = type
        while let cls = current, cls !== NSView.self {
            if NSStringFromClass(cls).contains("NSHostingView") { isHost = true; break }
            current = class_getSuperclass(cls)
        }
        hostClasses[ObjectIdentifier(type)] = isHost
        return isHost
    }

    /// True when `view` is a host view in the window whose list is moving:
    /// its answer to "is the pointer inside" is no until the list stops.
    /// Not while a mouse button is down: a drag over a list that scrolls
    /// under it is followed as it always was.
    fileprivate func holdsPointer(of view: NSView) -> Bool {
        guard Self.holdingPointer, NSEvent.pressedMouseButtons == 0,
              let window = view.window, window === movingWindow, isHost(view) else { return false }
        askedHosts.add(view)
        #if DEBUG
        Self.debugHeldAnswers += 1
        #endif
        return true
    }

    /// The list is still: each host view that asked while it moved, and
    /// has the pointer over it, gets a pointer move at the place the
    /// pointer already is. Only when its window is the one showing under
    /// the pointer, in front or not: that is where SwiftUI follows the
    /// pointer (its tracking area is active always).
    private func refreshPointer() {
        let hosts = askedHosts.allObjects
        askedHosts.removeAllObjects()
        let showing = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        for view in hosts {
            guard let window = view.window, window.isVisible, window.windowNumber == showing else { continue }
            let place = window.mouseLocationOutsideOfEventStream
            // The original answer: the two were swapped at install.
            guard view.inputConfig_pointerInside(view.convert(place, from: nil), in: view.bounds),
                  let event = NSEvent.mouseEvent(with: .mouseMoved, location: place, modifierFlags: NSEvent.modifierFlags,
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
            else { continue }
            view.mouseMoved(with: event)
            #if DEBUG
            Self.debugRefreshes += 1
            #endif
        }
    }

    private func moved(in window: NSWindow?) {
        lastMove = ProcessInfo.processInfo.systemUptime
        if let window { movingWindow = window }
        guard !Self.moving else { return }
        Self.moving = true
        #if DEBUG
        Self.holdingCursor = !Self.debugLeaveCursor
        Self.holdingPointer = !Self.debugLeavePointer
        #else
        Self.holdingCursor = true
        Self.holdingPointer = true
        #endif
        let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
            MainActor.assumeIsolated {
                let activity = ScrollActivity.shared
                if ProcessInfo.processInfo.systemUptime - activity.lastMove >= Self.quiet { activity.stop() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        guard Self.moving else { return }
        timer?.invalidate()
        timer = nil
        Self.moving = false
        Self.holdingCursor = false
        Self.holdingPointer = false
        movingWindow = nil
        CursorSetThrottle.listStopped()
        refreshPointer()
    }
}
