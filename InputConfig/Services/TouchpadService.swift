import Foundation
import os
import QuartzCore   // CACurrentMediaTime() for allocation-free monotonic clock

/// Identifies which physical touchpad surface the calibration sheet is
/// operating on. The calibration sheet shows this in a picker at the top
/// so the user can explicitly pick the device they want to set up:
///
/// * **dualSense / dualShock4**: real per-finger touchpad on the controller.
///   Saves a `TouchpadCalibration` (finger min/max + grid) and stores
///   `TouchpadRegion`s in `TouchpadService`.
/// * **macTrackpad**: the MacBook built-in trackpad. macOS doesn't expose
///   per-finger coordinates to sandboxed apps, so this mode falls back to
///   *cursor* zones: regions are stored in `CursorRegionService` and a
///   `.cursorRegion` binding fires when the system cursor is inside.
enum TouchpadDevice: String, Codable, CaseIterable, Identifiable {
    case dualSense
    case dualShock4
    case macTrackpad

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dualSense:   return "DualSense"
        case .dualShock4:  return "DualShock 4"
        case .macTrackpad: return "Mac Trackpad"
        }
    }

    /// SF Symbol name shown next to the picker entry.
    var iconName: String {
        switch self {
        case .dualSense, .dualShock4: return "gamecontroller.fill"
        case .macTrackpad:            return "rectangle.and.hand.point.up.left.fill"
        }
    }

    /// True when the calibration sheet's finger-sweep flow applies. Mac
    /// trackpad bypasses the sweep because cursor coordinates are already
    /// in absolute screen space.
    var canFingerCalibrate: Bool { self != .macTrackpad }


    /// True when this device's regions live in `CursorRegionService` (and
    /// produce `.cursorRegion` bindings) instead of `TouchpadService`.
    var usesCursorRegions: Bool { self == .macTrackpad }
}

/// Per-controller calibration. The user runs a calibration sweep once: as
/// they cover the surface, we record the min/max X/Y their finger actually
/// reaches. We then remap deltas so a "full sweep" of the calibrated area
/// equals one normalized unit, instead of using the nominal 1920×1080 box.
struct TouchpadCalibration: Codable, Hashable {
    var minX: Int
    var maxX: Int
    var minY: Int
    var maxY: Int
    /// Wall-clock time the calibration was last persisted. nil for the
    /// sentinel uncalibrated value; non-nil whenever the user has saved.
    /// Decoded leniently - older saves without this key still load fine.
    var savedAt: Date?
    /// Flat-packed grid of "touched" cells from the calibration UI. Stored
    /// row-major (col + row * cols). Optional so older saves without this
    /// key still decode and produce an empty grid. The size in the file
    /// drives the on-screen layout; we ship 12×7 by default but the view
    /// is permissive about the dimensions it gets back.
    var gridCells: [Bool]?

    var spanX: Int { max(1, maxX - minX) }
    var spanY: Int { max(1, maxY - minY) }

    /// Sentinel "not yet calibrated" value covering the full nominal range
    /// of a DualSense / DualShock touchpad.
    static let uncalibrated = TouchpadCalibration(minX: 0, maxX: 1919, minY: 0, maxY: 1079, savedAt: nil, gridCells: nil)

    /// True when the user has actually done a calibration sweep (i.e. the
    /// stored bounds differ from the uncalibrated sentinel OR a savedAt was
    /// ever recorded).
    var isUserCalibrated: Bool {
        savedAt != nil ||
            !(minX == TouchpadCalibration.uncalibrated.minX
              && maxX == TouchpadCalibration.uncalibrated.maxX
              && minY == TouchpadCalibration.uncalibrated.minY
              && maxY == TouchpadCalibration.uncalibrated.maxY)
    }
}

/// A user-defined zone on the touchpad surface. Coordinates are normalized
/// 0...1 so they survive different controllers / calibration changes. When
/// a finger enters the region, the region becomes "pressed" and binding
/// inputs of type `.touchpadRegion` referencing this region fire as if a
/// button was pushed.
/// A physical display, identified in a way that survives unplugging and
/// replugging: the panel's vendor, model and serial numbers. The name is
/// kept so a region whose display is not attached right now can still say
/// which one it belongs to. Displays that report no hardware identity
/// (some virtual and older ones) are told apart by name.
struct DisplayKey: Codable, Hashable {
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var name: String
    /// macOS's ID for the display, which tells apart two monitors of the
    /// same model that both report serial 0 (common through docks and
    /// DisplayLink). nil in regions saved before it was kept.
    var uuid: String? = nil

    private var hasHardwareIdentity: Bool { vendor != 0 || model != 0 || serial != 0 }

    static func == (a: DisplayKey, b: DisplayKey) -> Bool {
        if a.hasHardwareIdentity && b.hasHardwareIdentity {
            guard a.vendor == b.vendor && a.model == b.model && a.serial == b.serial else { return false }
            // Serial 0: macOS's ID tells the two apart, or the name, which
            // a display keeps across the reconnects that give it a new ID.
            // (Not transitive: keys sharing only an ID and keys sharing
            // only a name are each equal to a third that has both.)
            if a.serial == 0, let ua = a.uuid, let ub = b.uuid { return sameDisplay(ua, ub, a.name, b.name) }
            return true
        }
        // No hardware identity: macOS's ID, which tells apart two displays
        // sharing a name, or the name, which a display keeps across the
        // reconnects that give it a new ID.
        if let ua = a.uuid, let ub = b.uuid { return sameDisplay(ua, ub, a.name, b.name) }
        return a.name == b.name
    }

    /// The IDs of the displays attached now, kept by CursorRegionService.
    private static let attachedIDs = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    static func noteAttached(_ ids: Set<String>) { attachedIDs.withLock { $0 = ids } }

    /// By the ID, or the name for a display that came back with a new one.
    /// Two IDs both attached right now are two monitors, whatever macOS
    /// calls them: a region drawn on one fired on its twin.
    private static func sameDisplay(_ ua: String, _ ub: String, _ na: String, _ nb: String) -> Bool {
        if ua == ub { return true }
        guard na == nb else { return false }
        return !attachedIDs.withLock { $0.contains(ua) && $0.contains(ub) }
    }
    // Equality is by hardware when both keys have it and by name otherwise,
    // so two equal keys can differ in either; only a constant hash keeps
    // equal keys hashing equal. (Hashing by name broke that for one display
    // under two names.) Sets and maps of displays hold a handful at most.
    func hash(into h: inout Hasher) { h.combine(0) }
}

struct TouchpadRegion: Codable, Hashable, Identifiable {
    var id: UUID
    var name: String
    /// Normalized rectangle. minX/maxX in [0, 1], same for Y. Y=0 is the
    /// top of the touchpad (matches the helper's coordinate convention).
    var minX: Double
    var maxX: Double
    var minY: Double
    var maxY: Double
    /// Color index (0..colorPalette.count-1) used for UI rendering. Each
    /// new region cycles through the palette so they're easy to tell apart.
    var colorIndex: Int
    /// Screen regions only: the display this region belongs to, or nil for
    /// every display. A region drawn for the built-in screen then does not
    /// fire on an external monitor and is drawn in that screen's shape.
    /// Touchpad and stick zones leave it nil. Absent in files written
    /// before 1.5, which decode as nil: every display, as before.
    var display: DisplayKey? = nil
    /// Stick zones only: a ring sector instead of a rectangle. The bounds
    /// above then hold the sector's bounding box, so a build before 1.7
    /// reads the zone as the nearest rectangle. Absent everywhere else.
    var ring: RingSector? = nil
    /// Touchpad regions only: 1 for a Steam Controller's left trackpad. Nil
    /// is the main touchpad: a PlayStation pad's, or a Steam Controller's
    /// right trackpad. Absent in files written before 1.7, which read as
    /// the main touchpad, as before.
    var surface: Int? = nil
    /// Zone fields this build has no key for (written by a newer version),
    /// kept and written back so saving here does not delete them.
    var extraFields: [String: JSONValue] = [:]

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, minX, maxX, minY, maxY, colorIndex, display, ring, surface
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        minX = try c.decode(Double.self, forKey: .minX)
        maxX = try c.decode(Double.self, forKey: .maxX)
        minY = try c.decode(Double.self, forKey: .minY)
        maxY = try c.decode(Double.self, forKey: .maxY)
        colorIndex = try c.decode(Int.self, forKey: .colorIndex)
        display = try c.decodeIfPresent(DisplayKey.self, forKey: .display)
        ring = try c.decodeIfPresent(RingSector.self, forKey: .ring)
        surface = try c.decodeIfPresent(Int.self, forKey: .surface)
        extraFields = JSONValue.unknownFields(from: decoder, known: Set(CodingKeys.allCases.map(\.stringValue)))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(minX, forKey: .minX)
        try c.encode(maxX, forKey: .maxX)
        try c.encode(minY, forKey: .minY)
        try c.encode(maxY, forKey: .maxY)
        try c.encode(colorIndex, forKey: .colorIndex)
        try c.encodeIfPresent(display, forKey: .display)
        try c.encodeIfPresent(ring, forKey: .ring)
        try c.encodeIfPresent(surface, forKey: .surface)
        try JSONValue.encodeUnknownFields(extraFields, to: encoder)
    }

    /// Color palette regions cycle through. Kept in the model so it
    /// survives serialization and the UI doesn't need a separate lookup.
    static let colorPalette: [String] = ["mint", "cyan", "pink", "orange",
                                         "yellow", "purple", "indigo", "green"]

    init(id: UUID = UUID(), name: String, minX: Double, maxX: Double,
         minY: Double, maxY: Double, colorIndex: Int = 0, display: DisplayKey? = nil) {
        self.id = id
        self.name = name
        self.minX = min(minX, maxX)
        self.maxX = max(minX, maxX)
        self.minY = min(minY, maxY)
        self.maxY = max(minY, maxY)
        self.colorIndex = colorIndex
        self.display = display
    }

    /// Test whether the normalized point is inside this region.
    /// The far edges are open except at the surface's own edge, so two
    /// zones that share a border (the 4 by 4 grid) are not both pressed on it.
    func contains(normalizedX: Double, y: Double) -> Bool {
        if let ring { return ring.contains(x: normalizedX * 2 - 1, y: y * 2 - 1) }
        return normalizedX >= minX && (normalizedX < maxX || maxX >= 1) &&
            y >= minY && (y < maxY || maxY >= 1)
    }

    /// Travel bands (a trigger's or one axis's zones) keep their range in
    /// minY...maxY as a fraction of the travel, 0 at the low end; their
    /// width is zero, so a build before 1.7 never fires one.
    func containsTravel(_ fraction: Double) -> Bool {
        fraction >= minY && (fraction < maxY || maxY >= 1)
    }

    /// How much wider a zone reads while its row already holds: 2 percent
    /// of the surface, so a control resting on the edge does not chatter.
    static let holdMargin = 0.02

    /// The zone grown by `margin` on every side, within the surface: a
    /// rectangle or band on each edge, a ring on its inner and outer radius
    /// and, for a sector, at both ends by the same distance along its
    /// outer edge (a full ring has no ends). `margin` is a fraction of the
    /// 0...1 surface; a ring's radii live in the -1...1 stick space, where
    /// the same distance is twice as long.
    func widened(by margin: Double) -> TouchpadRegion {
        var r = self
        r.minX = max(0, minX - margin)
        r.maxX = min(1, maxX + margin)
        r.minY = max(0, minY - margin)
        r.maxY = min(1, maxY + margin)
        if var ring {
            let span = ring.span
            let radial = 2 * margin
            let degrees = radial / max(0.05, ring.outer) * 180 / .pi
            ring.inner = max(0, ring.inner - radial)
            ring.outer = min(1, ring.outer + radial)
            if span < 360 {
                let grown = span + 2 * degrees
                ring.start = RingSector.wrap(ring.start - degrees)
                ring.end = grown >= 360 ? ring.start : RingSector.wrap(ring.start + grown)
            }
            r.ring = ring
        }
        return r
    }

    /// A ring zone with its bounding box filled in.
    static func ring(name: String, _ ring: RingSector, colorIndex: Int) -> TouchpadRegion {
        let box = ring.boundingBox
        var r = TouchpadRegion(name: name, minX: box.minX, maxX: box.maxX,
                               minY: box.minY, maxY: box.maxY, colorIndex: colorIndex)
        r.ring = ring
        return r
    }

    /// A travel band from `from` to `to` of the travel.
    static func band(name: String, from: Double, to: Double, colorIndex: Int) -> TouchpadRegion {
        TouchpadRegion(name: name, minX: 0, maxX: 0, minY: from, maxY: to, colorIndex: colorIndex)
    }
}

/// A stick zone shaped as part of a ring: between two distances from the
/// center and two directions. Distances run 0 (center) to 1 (full
/// travel); directions are degrees counterclockwise from right, so up is
/// 90. The sector runs counterclockwise from `start` to `end`, and the two
/// equal (360 apart) make a whole ring.
struct RingSector: Codable, Hashable {
    var inner: Double
    var outer: Double
    var start: Double
    var end: Double

    /// Degrees from start to end, counterclockwise, in (0, 360].
    var span: Double {
        let d = Self.wrap(end - start)
        return d == 0 ? 360 : d
    }

    static func wrap(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        let d = degrees.truncatingRemainder(dividingBy: 360)
        return d < 0 ? d + 360 : d
    }

    /// Whether a stick point is inside; `x` runs left to right and `y` top
    /// to bottom, both -1...1, as the app reads a stick. The inner edge and
    /// the end direction are open, so two zones sharing an edge are not
    /// both pressed on it; a point past full travel counts as full travel.
    func contains(x: Double, y: Double) -> Bool {
        let r = min(1, hypot(x, y))
        guard r >= inner, r < outer || outer >= 1 else { return false }
        if span >= 360 { return true }
        let angle = atan2(-y, x) * 180 / .pi
        return Self.wrap(angle - start) < span
    }

    /// The point at a distance and direction, in the 0...1 surface space
    /// rectangles use (y = 0 at the top).
    static func point(r: Double, degrees: Double) -> CGPoint {
        let a = degrees * .pi / 180
        return CGPoint(x: (r * cos(a) + 1) / 2, y: (1 - r * sin(a)) / 2)
    }

    /// The smallest rectangle around the sector, in the 0...1 surface space.
    var boundingBox: CGRect {
        var pts = [Self.point(r: inner, degrees: start), Self.point(r: outer, degrees: start),
                   Self.point(r: inner, degrees: start + span), Self.point(r: outer, degrees: start + span)]
        for cardinal in stride(from: 0.0, to: 360, by: 90)
        where span >= 360 || Self.wrap(cardinal - start) < span {
            pts.append(Self.point(r: outer, degrees: cardinal))
        }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let minX = max(0, xs.min() ?? 0), maxX = min(1, xs.max() ?? 1)
        let minY = max(0, ys.min() ?? 0), maxY = min(1, ys.max() ?? 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// In range, inner below outer, directions in 0..<360 (end may equal
    /// start + 360 for a whole ring, which wraps to start).
    func clamped() -> RingSector {
        func f(_ v: Double, _ lo: Double, _ hi: Double, _ d: Double) -> Double { v.isFinite ? min(hi, max(lo, v)) : d }
        var s = RingSector(inner: f(inner, 0, 1, 0), outer: f(outer, 0, 1, 1),
                           start: Self.wrap(start), end: Self.wrap(end))
        if s.inner > s.outer { swap(&s.inner, &s.outer) }
        if s.outer - s.inner < 0.02 { s.outer = min(1, s.inner + 0.02); s.inner = s.outer - 0.02 }
        return s
    }
}

/// Holds the DualSense / DualShock 4 touchpad state the GameController
/// framework feeds in (`ingestGameControllerTouchpad`): finger positions,
/// per-finger motion, regions, and tap gestures.
///
/// `MappingEngine` pulls the latest per-finger delta out of `consumeDelta(...)`
/// each frame. The "consume" naming is deliberate: the call resets the
/// accumulator so a slow caller cannot accidentally double-count motion.
final class TouchpadService: @unchecked Sendable {
    static let shared = TouchpadService()

    /// Per-finger normalized delta-since-last-consume. Values are in roughly
    /// [-1, 1] but can exceed it on a fast swipe; consumers clamp.
    struct FingerDelta {
        var dx: Float = 0
        var dy: Float = 0
        var active: Bool = false
    }

    private let lock = NSLock()
    private var finger0Delta = FingerDelta()
    private var finger1Delta = FingerDelta()

    /// Most recent finger position keyed by (finger, contactId). Used to
    /// compute deltas. We track contactId so that finger-lift / finger-replace
    /// resets the baseline instead of producing a huge jump on touchdown.
    private var lastF0Pos: (id: UInt8, x: Int, y: Int)?
    private var lastF1Pos: (id: UInt8, x: Int, y: Int)?

    /// Reference count of the touchpad's users. MappingEngine retains while
    /// a touchpad-using preset is active; the calibration UI and the
    /// visualizer retain while open. When the last one lets go, the touch
    /// state is reset so nothing carries into the next preset.
    private var retainCount = 0

    /// Touchpad surface dimensions in native units. We use the
    /// larger DualSense bounds; DS4 reports slightly smaller Y, which still
    /// normalizes correctly since deltas are unit-divided.
    private let surfaceWidth: Float = 1920
    private let surfaceHeight: Float = 1080

    /// Currently active calibration. Loaded from UserDefaults at init; saved
    /// when the calibration view writes a new sweep.
    private var calibration: TouchpadCalibration = .uncalibrated
    private static let calibrationKey = "InputConfig.touchpadCalibration.v1"

    /// User-defined regions for tap-style mapping. Persisted alongside
    /// calibration so they survive app restarts.
    private var regions: [TouchpadRegion] = []
    private static let regionsKey = "InputConfig.touchpadRegions.v1"

    /// Region IDs currently being touched by any finger. Updated whenever a
    /// finger position changes; consumed by MappingEngine's checkInput.
    private var pressedRegions: Set<UUID> = []

    /// Latest absolute finger positions, used by the calibration view to
    /// paint touched cells. Reset on finger lift.
    private var currentF0: (x: Int, y: Int)?
    private var currentF1: (x: Int, y: Int)?

    /// The two finger slots of the surface now, 0 to 1 across from the
    /// left and down from the top, nil for a slot with no finger, for the
    /// Virtual Controller to pass through. Each finger keeps its own slot:
    /// a game tracks fingers by slot, so the second finger must not move
    /// into the first slot when the first one lifts.
    var liveFingers: [SIMD2<Float>?] {
        // Written under the lock by the input path, read every poll.
        lock.lock()
        let fingers = [currentF0, currentF1]
        lock.unlock()
        return fingers.map { finger in
            finger.map { SIMD2(max(0, min(1, Float($0.x) / surfaceWidth)), max(0, min(1, Float($0.y) / surfaceHeight))) }
        }
    }


    /// Last device the calibration sheet was opened against. Stored in
    /// UserDefaults so the picker remembers the user's preference between
    /// sessions. Not used by the runtime pipeline; this is a UI hint only.
    private static let activeDeviceKey = "InputConfig.touchpadActiveDevice.v2"

    /// Which surface this instance tracks: 0 the main one (`shared`), 1 a
    /// Steam Controller's left trackpad (`second`). Each surface has its
    /// own fingers, deltas, taps and gestures; zones and calibration belong
    /// to the main surface.
    let surface: Int

    /// The left trackpad of a Steam Controller, the second surface.
    static let second = TouchpadService(surface: 1)
    /// A Steam Controller's right trackpad: its rows are main-surface rows,
    /// but it has its own instance, so it never competes with a PlayStation
    /// touchpad in the same preset and never takes that pad's calibration.
    /// It shares the preset's zones (see `load`).
    static let steamRight = TouchpadService(surface: 2)

    /// The instance for a touchpad input's surface; `steam` for a row on a
    /// Steam Controller.
    static func forSurface(_ surface: Int?, steam: Bool = false) -> TouchpadService {
        surface == 1 ? second : (steam ? steamRight : shared)
    }

    private init(surface: Int = 0) {
        self.surface = surface
        guard surface == 0 else { return }
        loadCalibration()
        // 1.7 has no Calibrate Touchpad (macOS reports the whole pad), so a
        // calibration saved in 1.6 would scale motion with no way to undo
        // it: it is put back to the whole pad once.
        if !UserDefaults.standard.bool(forKey: Self.calibrationResetKey) {
            UserDefaults.standard.set(true, forKey: Self.calibrationResetKey)
            if calibration != .uncalibrated { saveCalibration(.uncalibrated) }
        }
        loadRegions()
    }

    // MARK: - Lifecycle

    /// Count a user of the touchpad. Pair every call with `release()`.
    /// The GameController framework feeds the touch data (the separate
    /// TouchpadHelper process it once came from could not run on macOS 14
    /// and later, the minimum, and was removed).
    func retain() {
        lock.lock()
        // Motion swiped while nobody read the pad is not this user's: kept,
        // it went out as one pointer jump on the first frame of the preset.
        // Contact and the last positions stay, so the next sample measures
        // from where the finger is.
        if retainCount == 0 {
            finger0Delta.dx = 0; finger0Delta.dy = 0
            finger1Delta.dx = 0; finger1Delta.dy = 0
        }
        retainCount += 1
        lock.unlock()
    }

    /// Let go of the touchpad. When the last user lets go, the per-preset
    /// touch state is reset, so gestures and pressed regions cannot carry
    /// over into the next preset.
    func release() {
        lock.lock()
        retainCount = max(0, retainCount - 1)
        let last = (retainCount == 0)
        lock.unlock()
        if last { resetTouchState() }
    }

    private func resetTouchState() {
        lock.lock()
        finger0Delta = FingerDelta()
        finger1Delta = FingerDelta()
        lastF0Pos = nil
        lastF1Pos = nil
        // Also clear gesture + region runtime state so a half-formed two-finger
        // tap or a still-pressed region can't carry over and fire under the next
        // preset after a stop / preset switch.
        currentF0 = nil
        currentF1 = nil
        pendingGesture = nil
        gestureFiredAt = nil
        twoFingerStartedAt = nil
        twoFingerMotionMagnitude = 0
        // The tap detector too, or the first tap after a reconnect counted
        // as the end of the old contact (too long to be a tap), and a click
        // held at the drop kept every tap suppressed.
        oneFingerStartedAt = nil
        oneFingerMotionMagnitude = 0
        oneFingerSawPress = false
        oneFingerSawSecond = false
        twoFingerSawPress = false
        twoFingerLiftDeadline = nil
        lastOneFingerTapAt = 0
        touchpadButtonDown = false
        pressedRegions.removeAll()
        // A region under a resting finger has no deadline, so it has to be
        // cleared here too or it stays pressed into the next preset.
        regionPressExpiry.removeAll()
        regionPressStart.removeAll()
        lock.unlock()
    }

    /// The pad giving touch data went away (Bluetooth drop, sleep, battery).
    /// No further touch event will arrive to lift a finger that was resting
    /// on a region, and that region has no deadline, so its key would stay
    /// held. Clear every finger and region; the next touch starts fresh.
    func touchSourceDisconnected() {
        resetTouchState()
    }

    // MARK: - Consumer API (MappingEngine)

    /// Read & clear the accumulated delta for the given finger and axis.
    /// Returns a value normalized so `1.0` corresponds to one full sweep of
    /// the *calibrated* surface in a single frame.
    func consumeDelta(finger: Int, axis: TouchpadAxis) -> Float {
        lock.lock()
        defer { lock.unlock() }

        let key = finger == 1 ? 1 : 0
        var d = key == 0 ? finger0Delta : finger1Delta
        let value: Float
        switch axis {
        case .x:
            value = d.dx / Float(calibration.spanX)
            d.dx = 0
        case .y:
            // Both axes over one length: the pad's native units are about
            // square per millimeter, while the pad is twice as wide as it is
            // tall, so dividing each axis by its own span made a vertical
            // slide move the pointer twice as far as the same horizontal one.
            value = d.dy / Float(calibration.spanX)
            d.dy = 0
        }
        if key == 0 { finger0Delta = d } else { finger1Delta = d }
        return value
    }

    /// How much farther 1.5 moved a vertical slide than a horizontal one:
    /// it divided each axis by its own span. Rows recorded before 1.6 keep
    /// that feel (see LegacyRowCheck.isOlderRow).
    var legacyVerticalScale: Float {
        lock.lock()
        defer { lock.unlock() }
        return Float(calibration.spanX) / Float(calibration.spanY)
    }

    /// Same value `consumeDelta` would return, but WITHOUT zeroing the
    /// accumulator. Lets the binding evaluator decide whether the
    /// binding is active without "spending" the delta the
    /// continuous-output pass will need to read in the same frame.
    /// Earlier code called `consumeDelta` for the activity check AND
    /// again for the analog output, which meant the second read saw 0
    /// and analog touchpad-to-mouse mappings only fired on entry.
    func peekDelta(finger: Int, axis: TouchpadAxis) -> Float {
        lock.lock()
        defer { lock.unlock() }
        let d = finger == 1 ? finger1Delta : finger0Delta
        switch axis {
        case .x: return d.dx / Float(calibration.spanX)
        case .y: return d.dy / Float(calibration.spanX)
        }
    }

    /// Drain the accumulated per-frame deltas after the mapping engine has read
    /// them via peekDelta. Called once at the end of every poll frame. Unlike
    /// consumeDelta, this lets multiple bindings on the same finger+axis read
    /// the same value within the frame, then clears the motion exactly once.
    /// Only dx/dy is cleared; finger-contact state is left intact.
    func endFrame() {
        lock.lock()
        finger0Delta.dx = 0
        finger0Delta.dy = 0
        finger1Delta.dx = 0
        finger1Delta.dy = 0
        lock.unlock()
    }

    /// True while the given finger is in contact with the touchpad.
    func isFingerActive(_ finger: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (finger == 1 ? finger1Delta : finger0Delta).active
    }

    /// Latest absolute (x, y) of the given finger in device-native units, or
    /// nil if the finger is not currently in contact. Used by the calibration
    /// view to draw a live cursor and to mark touched grid cells.
    func currentPosition(finger: Int) -> (x: Int, y: Int)? {
        #if DEBUG
        if finger == 0, let start = debugSwipeStart {
            // Marketing capture: one finger sweeping left to right across a
            // DualSense pad on a gentle arc, 3 s on, 1 s lifted, repeating.
            let phase = Date().timeIntervalSince(start).truncatingRemainder(dividingBy: 4.0)
            guard phase < 3.0 else { return nil }
            let u = phase / 3.0
            return (x: Int(200 + 1520 * u), y: Int(540 + 230 * sin(u * .pi * 1.2)))
        }
        #endif
        lock.lock(); defer { lock.unlock() }
        return finger == 1 ? currentF1 : currentF0
    }
    #if DEBUG
    /// Set by the `inputconfig.debug.swipe` hook; nil ends the swipe.
    nonisolated(unsafe) var debugSwipeStart: Date?
    #endif

    /// Device-native touchpad bounds (DualSense values; DS4 is similar).
    var nominalSurfaceSize: (width: Int, height: Int) {
        (Int(surfaceWidth), Int(surfaceHeight))
    }

    // MARK: - GameController-framework feed
    //
    // macOS 14+ started surfacing DualSense / DualShock 4 touchpad
    // coordinates through the GameController framework's physical input
    // profile (as `GCDualSenseGamepad.touchpadPrimary / .touchpadSecondary`
    // direction pads). On those systems the helper subprocess returns
    // empty data because gamecontrollerd has the device open and the
    // touchpad bytes never reach our IOHIDManager.
    //
    // This entry point lets `GameControllerService` push the touchpad
    // values it reads from the profile straight into the same finger /
    // region pipeline the helper writes to. Coordinates are in the same
    // normalized -1...1 space the direction pads use; we remap into the
    // device-native (0..1920, 0..1080) box used for region matching and
    // calibration.
    /// True once finger data has arrived through the GameController
    /// framework, which reports the whole pad as -1...1 and needs no
    /// calibration; the calibration flow exists for the raw HID helper.
    private(set) var isFedByGameController = false
    /// Finger samples received from the GameController feed, for the debug
    /// readout: proves the feed is alive independent of what is on the pad.
    private(set) var gameControllerSampleCount = 0

    /// Horizontal motion per unit of x on the surface feeding now: below 1
    /// for a square pad on this wide surface, so a slide moves the pointer
    /// the same distance either way while positions still span the whole
    /// surface (zones need the full width). Under `lock`.
    private var motionScaleX: Float = 1

    func ingestGameControllerTouchpad(
        f0Active: Bool, f0NormalizedX: Float, f0NormalizedY: Float,
        f1Active: Bool, f1NormalizedX: Float, f1NormalizedY: Float,
        xMotionScale: Float = 1
    ) {
        // GCDualSenseGamepad reports the touchpad as a direction pad:
        //   xAxis ∈ [-1, 1] with +1 at the RIGHT edge,
        //   yAxis ∈ [-1, 1] with +1 at the TOP.
        // The helper's coordinate convention has Y=0 at the TOP, so we
        // flip Y before mapping into native pixels.
        func nativeX(_ n: Float) -> Int {
            let clamped = max(-1, min(1, n))
            return Int((clamped + 1) / 2 * surfaceWidth)
        }
        func nativeY(_ n: Float) -> Int {
            let clamped = max(-1, min(1, n))
            return Int((1 - (clamped + 1) / 2) * surfaceHeight)
        }
        let f0X = nativeX(f0NormalizedX)
        let f0Y = nativeY(f0NormalizedY)
        let f1X = nativeX(f1NormalizedX)
        let f1Y = nativeY(f1NormalizedY)

        lock.lock()
        defer { lock.unlock() }
        if !isFedByGameController && (f0Active || f1Active) { isFedByGameController = true }
        gameControllerSampleCount &+= 1
        motionScaleX = xMotionScale

        // Synthetic contact IDs (0 and 1, one per finger slot) so
        // applyFinger's "same finger" delta accumulation works the same
        // way it does for helper-sourced data. A lift clears the slot's
        // last position, so the next touch starts a fresh baseline rather
        // than a delta spike; the ID itself never changes.
        if f0Active {
            let existingID = lastF0Pos?.id ?? 0
            applyFinger(active: true, id: existingID, x: f0X, y: f0Y,
                        last: &lastF0Pos, delta: &finger0Delta)
        } else {
            applyFinger(active: false, id: 0, x: 0, y: 0,
                        last: &lastF0Pos, delta: &finger0Delta)
        }
        if f1Active {
            let existingID = lastF1Pos?.id ?? 1
            applyFinger(active: true, id: existingID, x: f1X, y: f1Y,
                        last: &lastF1Pos, delta: &finger1Delta)
        } else {
            applyFinger(active: false, id: 0, x: 0, y: 0,
                        last: &lastF1Pos, delta: &finger1Delta)
        }
        updateCurrentPositions(f0Active: f0Active, f0X: f0X, f0Y: f0Y,
                               f1Active: f1Active, f1X: f1X, f1Y: f1Y)
    }

    // MARK: - Calibration

    /// Persist a new calibration. Pass `.uncalibrated` to reset to defaults.
    /// Writes to BOTH `UserDefaults` and a JSON file in Application Support
    /// so that even if one storage layer hiccups (UserDefaults sync timing,
    /// container migration), the other will recover the value on next launch.
    func saveCalibration(_ new: TouchpadCalibration) {
        var stamped = new
        // Don't stamp the uncalibrated sentinel - that's a reset, not a save.
        if !(new.minX == TouchpadCalibration.uncalibrated.minX
             && new.maxX == TouchpadCalibration.uncalibrated.maxX
             && new.minY == TouchpadCalibration.uncalibrated.minY
             && new.maxY == TouchpadCalibration.uncalibrated.maxY) {
            stamped.savedAt = Date()
        }
        // A restored backup comes through here too, so a tiny or inverted
        // range never reaches the divisor.
        guard Self.isValidCalibration(stamped) else { return }
        lock.lock()
        calibration = stamped
        lock.unlock()
        guard let data = try? JSONEncoder().encode(stamped) else { return }
        UserDefaults.standard.set(data, forKey: Self.calibrationKey)
        try? data.write(to: Self.calibrationFileURL, options: .atomic)
        #if DEBUG
        print("[TouchpadService] saved calibration: X \(stamped.minX)-\(stamped.maxX) Y \(stamped.minY)-\(stamped.maxY) at \(String(describing: stamped.savedAt)) → \(Self.calibrationFileURL.path)")
        #endif
    }

    /// A calibration is usable only when both axes have a positive span. A
    /// persisted inverted or degenerate range (maxX <= minX, from a corrupt
    /// file or a half-finished sweep) would otherwise collapse the divisor and
    /// make the axis wildly oversensitive.
    /// It must also cover at least a third of the pad each way: a sweep of
    /// a few units (a resting finger) made the pointer jump 100 times as far.
    static let minimumSpanX = 1920 / 3
    static let minimumSpanY = 1080 / 3
    static func isValidCalibration(_ c: TouchpadCalibration) -> Bool {
        return c.maxX - c.minX >= minimumSpanX && c.maxY - c.minY >= minimumSpanY
    }

    private static let calibrationResetKey = "InputConfig.touchpadCalibrationReset17"

    private func loadCalibration() {
        // Prefer the on-disk file (more reliable across container migrations),
        // fall back to UserDefaults for older installs.
        if let data = try? Data(contentsOf: Self.calibrationFileURL),
           let decoded = try? JSONDecoder().decode(TouchpadCalibration.self, from: data),
           Self.isValidCalibration(decoded) {
            calibration = decoded
            #if DEBUG
            print("[TouchpadService] loaded calibration from file: X \(decoded.minX)-\(decoded.maxX) Y \(decoded.minY)-\(decoded.maxY)")
            #endif
            return
        }
        if let data = UserDefaults.standard.data(forKey: Self.calibrationKey),
           let decoded = try? JSONDecoder().decode(TouchpadCalibration.self, from: data),
           Self.isValidCalibration(decoded) {
            calibration = decoded
            // Promote to the file store so future reads use the canonical path.
            try? data.write(to: Self.calibrationFileURL, options: .atomic)
            #if DEBUG
            print("[TouchpadService] loaded calibration from UserDefaults: X \(decoded.minX)-\(decoded.maxX) Y \(decoded.minY)-\(decoded.maxY)")
            #endif
        }
    }

    // MARK: - Active device (UI-only state)

    /// The device the calibration sheet was last operating on. Persisted
    /// so the picker re-opens to the same selection.
    func currentActiveDevice() -> TouchpadDevice {
        let raw = UserDefaults.standard.string(forKey: Self.activeDeviceKey) ?? ""
        return TouchpadDevice(rawValue: raw) ?? .dualSense
    }

    /// On-disk calibration location. Lives in the same Application Support
    /// directory as presets so it's covered by the Export Backup feature.
    private static let calibrationFileURL: URL = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("InputConfig", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("touchpadCalibration.json")
    }()

    // MARK: - Regions

    /// Snapshot of the current region list. UI iterates over this.
    func allRegions() -> [TouchpadRegion] {
        lock.lock(); defer { lock.unlock() }
        return regions
    }

    /// Look up a region by ID. Returns nil if it's been deleted.
    func region(with id: UUID) -> TouchpadRegion? {
        lock.lock(); defer { lock.unlock() }
        return regions.first(where: { $0.id == id })
    }

    /// Pressed set with expired tap-latches dropped at read time. A fast tap
    /// that lands between poll frames stays visible for its latch window, but
    /// once the latch elapses no future finger event would prune it, so we
    /// check expiry here. Held fingers keep refreshing their expiry via the
    /// continuous ingest path, so they are never dropped early. Call locked.
    private func livePressedRegionsLocked() -> Set<UUID> {
        let now = ProcessInfo.processInfo.systemUptime
        return pressedRegions.filter { (regionPressExpiry[$0] ?? .infinity) > now }
    }

    /// True when any finger is currently inside the region. While the
    /// row already holds (`active`), a finger within `holdMargin` of the
    /// zone still counts, so one resting on the edge does not chatter.
    func isRegionPressed(_ id: UUID, active: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if pressedRegions.contains(id), (regionPressExpiry[id] ?? .infinity) > ProcessInfo.processInfo.systemUptime {
            return true
        }
        guard active, let region = regions.first(where: { $0.id == id }),
              (region.surface == 1) == (surface == 1) else { return false }
        let r = region.widened(by: TouchpadRegion.holdMargin)
        let w = Double(surfaceWidth), h = Double(surfaceHeight)
        for finger in [currentF0, currentF1] {
            if let finger, r.contains(normalizedX: Double(finger.x) / w, y: Double(finger.y) / h) { return true }
        }
        return false
    }

    /// Where a finger inside a zone is, as a fraction of the pad, (0, 0) at
    /// the top left, for a zone that works as a stick; nil with no finger
    /// in it. The zone is read a little wider, as for a held press.
    func fingerPoint(inRegion id: UUID) -> (point: CGPoint, region: TouchpadRegion)? {
        lock.lock(); defer { lock.unlock() }
        guard let region = regions.first(where: { $0.id == id }),
              (region.surface == 1) == (surface == 1) else { return nil }
        let r = region.widened(by: TouchpadRegion.holdMargin)
        let w = Double(surfaceWidth), h = Double(surfaceHeight)
        guard w > 0, h > 0 else { return nil }
        for finger in [currentF0, currentF1] {
            guard let finger else { continue }
            let x = Double(finger.x) / w, y = Double(finger.y) / h
            if r.contains(normalizedX: x, y: y) { return (CGPoint(x: x, y: y), region) }
        }
        return nil
    }

    /// Combined regions + pressed-set snapshot under a single lock
    /// acquisition. Cheaper than calling allRegions() + isRegionPressed()
    /// per region (which would take 1 + N locks). Used by view-side
    /// polling that needs both pieces of state per frame.
    func snapshotRegions() -> (regions: [TouchpadRegion], pressed: Set<UUID>) {
        lock.lock(); defer { lock.unlock() }
        return (regions, livePressedRegionsLocked())
    }

    // MARK: - Gesture detection

    /// True for exactly one read after a two-finger tap is detected
    /// (both fingers touched and lifted within ~250ms with very little
    /// motion). The engine's 120 Hz poll consumes the flag via
    /// `consumeGesture(_:)`. View-side observers should use
    /// `peekGesture(_:)` so they don't steal the engine's wake-up.
    private var pendingGesture: TouchpadGestureKind?
    /// Time the current two-finger gesture window started, or nil when
    /// fewer than two fingers are down. Monotonic CACurrentMediaTime
    /// seconds so it doesn't pay Date allocation on every HID report.
    /// One-finger tap: contact started, motion so far, and whether the pad
    /// was physically pressed at any point during the contact (a click is
    /// not a tap; the press has its own binding as button 13).
    private var oneFingerStartedAt: CFTimeInterval?
    private var oneFingerMotionMagnitude: Double = 0
    private var oneFingerSawPress = false
    private var oneFingerSawSecond = false
    /// Latest state of the touchpad's physical button, fed by the
    /// controller poll so a click never reads as a tap.
    private var touchpadButtonDown = false
    /// A two-finger tap qualified while both fingers were down; fire it as
    /// soon as the second finger lifts, if that happens before this
    /// deadline. Fingers never lift in the same frame, and requiring it
    /// silently ate almost every two-finger tap.
    private var twoFingerLiftDeadline: CFTimeInterval?
    /// When the last one-finger tap lifted, for double-tap detection.
    private var lastOneFingerTapAt: CFTimeInterval = 0
    private let doubleTapWindow: CFTimeInterval = 0.35
    private func fireGesture(_ kind: TouchpadGestureKind) {
        pendingGesture = kind
        pendingGestureAt = CACurrentMediaTime()
        gestureFiredAt = nil
        if let cb = scanGestureCallback { DispatchQueue.main.async { cb(kind) } }
    }
    func setTouchpadButtonPressed(_ pressed: Bool) {
        lock.lock()
        touchpadButtonDown = pressed
        if pressed {
            oneFingerSawPress = true
            // A two-finger click is a press, not a two-finger tap.
            if twoFingerStartedAt != nil { twoFingerSawPress = true }
            twoFingerLiftDeadline = nil
        }
        lock.unlock()
    }
    /// The pad was pressed while two fingers were down: a click, which has
    /// its own button 13 row, so no two-finger tap fires at the lift.
    private var twoFingerSawPress = false
    /// Scan hook: a detected gesture is reported here as well as being
    /// held for the engine, so Scan can capture a tap.
    var scanGestureCallback: ((TouchpadGestureKind) -> Void)?
    private var twoFingerStartedAt: CFTimeInterval?
    /// Accumulated motion magnitude (in native units) during the window.
    /// We cancel the tap if either finger moved more than `tapMotionLimit`.
    private var twoFingerMotionMagnitude: Double = 0
    private let tapMaxDuration: CFTimeInterval = 0.30
    private let tapMotionLimit: Double = 180    // native px (DualSense 1920x1080)

    /// Returns true for ~80 ms after a gesture fires, then false.
    /// The engine's poll loop sees this as a press-then-release edge
    /// (true on the first read after the gesture detector flagged it,
    /// false on the subsequent reads), which is what every other
    /// binding type expects. The previous "return true exactly once"
    /// version never produced the falling edge so outputs bound to
    /// a gesture only fired a press, never the release - any output
    /// that depends on release (key-up, mouse-button-up, MIDI
    /// note-off) was left stuck.
    func consumeGesture(_ kind: TouchpadGestureKind) -> Bool {
        lock.lock(); defer { lock.unlock() }
        expireStaleGestureLocked()
        guard Self.gesture(pendingGesture, counts: kind) else { return false }
        let now = CACurrentMediaTime()
        if gestureFiredAt == nil {
            gestureFiredAt = now
            return true
        }
        // Hold the active flag for the hold window so the engine
        // polls see one or two more "true" reads before flipping to
        // false on its own re-read. After the window we clear and
        // start producing false again.
        if now - (gestureFiredAt ?? 0) < gestureHoldWindow {
            return true
        }
        pendingGesture = nil
        gestureFiredAt = nil
        return false
    }
    private var gestureFiredAt: CFTimeInterval?
    private let gestureHoldWindow: CFTimeInterval = 0.08

    /// Read-only check that doesn't clear the flag. Useful for
    /// view-side indicators.
    func peekGesture(_ kind: TouchpadGestureKind) -> Bool {
        lock.lock(); defer { lock.unlock() }
        expireStaleGestureLocked()
        return Self.gesture(pendingGesture, counts: kind)
    }

    /// The second tap of a double tap is a tap too, as on a Mac trackpad:
    /// a tap-to-click row clicks on both, so tap-tap opens a file, and a
    /// double-tap row fires as well. Only the tap kind was set before, so
    /// every second quick tap was dropped by tap-to-click.
    private static func gesture(_ pending: TouchpadGestureKind?, counts kind: TouchpadGestureKind) -> Bool {
        pending == kind || (kind == .oneFingerTap && pending == .doubleTap)
    }

    /// When the pending gesture was recognized.
    private var pendingGestureAt: CFTimeInterval = 0

    /// A gesture no row read within half a second is dropped: with nothing
    /// consuming it (no preset bound to it) the flag stayed set for good
    /// and kept its row highlighted in the editor.
    /// One a row read once and never again (its preset stopped inside the
    /// hold window) is dropped a quarter second past that window, for the
    /// same reason.
    private func expireStaleGestureLocked() {
        guard pendingGesture != nil,
              Self.gestureIsStale(firedAt: gestureFiredAt, pendingAt: pendingGestureAt,
                                  now: CACurrentMediaTime(), holdWindow: gestureHoldWindow) else { return }
        pendingGesture = nil
        gestureFiredAt = nil
    }

    nonisolated static func gestureIsStale(firedAt: CFTimeInterval?, pendingAt: CFTimeInterval,
                                           now: CFTimeInterval, holdWindow: CFTimeInterval) -> Bool {
        if let firedAt { return now - firedAt > holdWindow + 0.25 }
        return now - pendingAt > 0.5
    }

    /// Run the gesture state machine against the latest finger state.
    /// Called from `updateCurrentPositions` so it sees the same data
    /// the region matcher uses.
    fileprivate func updateGestureDetector(
        f0Active: Bool, f0DX: Float, f0DY: Float,
        f1Active: Bool, f1DX: Float, f1DY: Float
    ) {
        let nowMono = CACurrentMediaTime()
        // One-finger tap: first finger only, short, still, and never pressed.
        if f0Active {
            if oneFingerStartedAt == nil {
                oneFingerStartedAt = nowMono
                oneFingerMotionMagnitude = 0
                oneFingerSawPress = touchpadButtonDown
                oneFingerSawSecond = f1Active
            } else {
                oneFingerMotionMagnitude += Double(abs(f0DX) + abs(f0DY))
                if touchpadButtonDown { oneFingerSawPress = true }
                if f1Active { oneFingerSawSecond = true }
            }
        } else if let started = oneFingerStartedAt {
            let elapsed = nowMono - started
            if elapsed <= tapMaxDuration
                && oneFingerMotionMagnitude <= tapMotionLimit
                && !oneFingerSawPress && !oneFingerSawSecond {
                // Second tap inside the window is a double tap; otherwise a
                // single tap, which also starts a double-tap window.
                if started - lastOneFingerTapAt <= doubleTapWindow {
                    fireGesture(.doubleTap)
                    lastOneFingerTapAt = 0
                } else {
                    fireGesture(.oneFingerTap)
                    lastOneFingerTapAt = nowMono
                }
            }
            oneFingerStartedAt = nil
            oneFingerMotionMagnitude = 0
        }
        // A qualified two-finger tap waiting for the last finger to lift.
        if let deadline = twoFingerLiftDeadline {
            if !f0Active && !f1Active {
                // Only inside the window: a finger resting still sends no
                // events, so its lift could arrive seconds later.
                if nowMono <= deadline { fireGesture(.twoFingerTap) }
                twoFingerLiftDeadline = nil
            } else if nowMono > deadline {
                twoFingerLiftDeadline = nil
            }
        }
        let bothDown = f0Active && f1Active
        if bothDown {
            if twoFingerStartedAt == nil {
                twoFingerStartedAt = nowMono
                twoFingerMotionMagnitude = 0
                twoFingerSawPress = touchpadButtonDown
            } else {
                if touchpadButtonDown { twoFingerSawPress = true }
                // Accumulate per-frame motion on both fingers.
                let dm = Double(abs(f0DX) + abs(f0DY) + abs(f1DX) + abs(f1DY))
                twoFingerMotionMagnitude += dm
            }
        } else if let started = twoFingerStartedAt {
            // Both-down window ended. Decide tap vs ignore.
            let elapsed = nowMono - started
            if elapsed <= tapMaxDuration && twoFingerMotionMagnitude <= tapMotionLimit && !twoFingerSawPress && !touchpadButtonDown {
                if !f0Active && !f1Active {
                    fireGesture(.twoFingerTap)
                } else {
                    // One finger is still down; give the other 150 ms to lift.
                    twoFingerLiftDeadline = nowMono + 0.15
                }
            }
            twoFingerStartedAt = nil
            twoFingerMotionMagnitude = 0
            twoFingerSawPress = false
        }
    }

    /// Replace the working set. Regions belong to presets (see
    /// `Preset.touchpadRegions`); the editor calls this as zones are drawn
    /// and the preset captures the result on Save. Nothing is written to
    /// disk here.
    func saveRegions(_ newRegions: [TouchpadRegion]) {
        load(newRegions)
    }

    /// Make these the regions in play: the running preset's, or the one
    /// being edited.
    /// Posted after the regions change, for the editor's undo history.
    static let regionsDidChange = Notification.Name("InputConfig.touchpadRegionsDidChange")

    func load(_ newRegions: [TouchpadRegion]) {
        defer {
            if self === TouchpadService.shared {
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.regionsDidChange, object: nil) }
            }
        }
        lock.lock()
        regions = newRegions
        // Drop pressed-state entries for regions that no longer exist, and
        // their latch, which brought a deleted zone back for a moment.
        let ids = Set(newRegions.map(\.id))
        pressedRegions = pressedRegions.filter { ids.contains($0) }
        regionPressExpiry = regionPressExpiry.filter { ids.contains($0.key) }
        regionPressStart = regionPressStart.filter { ids.contains($0.key) }
        // A finger resting still sends nothing, so test it against the new
        // bounds now: a zone moved off it lets go at once.
        recomputePressedRegions(f0Active: currentF0 != nil, f0X: currentF0?.x ?? 0, f0Y: currentF0?.y ?? 0,
                                f1Active: currentF1 != nil, f1X: currentF1?.x ?? 0, f1Y: currentF1?.y ?? 0)
        lock.unlock()
        // The Steam right pad reads the main touchpad's regions, the left
        // pad its own.
        if self === TouchpadService.shared {
            TouchpadService.steamRight.load(newRegions.filter { $0.surface != 1 })
            TouchpadService.second.load(newRegions.filter { $0.surface == 1 })
        }
    }

    /// Regions the app kept app-wide before 1.5, read once so the
    /// migration can hand them to the presets that use them.
    static func legacyAppWideRegions() -> [TouchpadRegion] {
        guard let data = UserDefaults.standard.data(forKey: regionsKey),
              let decoded = try? JSONDecoder().decode([TouchpadRegion].self, from: data) else { return [] }
        return decoded
    }

    private func loadRegions() {
        // The working set starts empty; a preset fills it when it runs or
        // is edited. (Before 1.5 this read an app-wide list from defaults.)
        regions = []
    }

    /// Minimum time a region stays "pressed" after a finger touches it. A
    /// light tap can land and lift between two engine poll frames; without
    /// the latch the press was overwritten before the poll loop ever saw it,
    /// so quick regional taps silently did nothing.
    private let regionPressLatch: TimeInterval = 0.04
    private var regionPressExpiry: [UUID: TimeInterval] = [:]
    /// When the press of each region under a finger began. Guarded by `lock`.
    private var regionPressStart: [UUID: TimeInterval] = [:]

    /// When a region the finger just left lets go. The latch promises only
    /// that a press lasts `latch` from its start: a tap shorter than that
    /// is kept until then, and a region held longer lets go on the sample
    /// where the finger leaves. Started at the leave whatever the press had
    /// lasted, a slide from one region into the next read both pressed for
    /// the length of the latch.
    nonisolated static func regionLatchEnd(pressStart: TimeInterval, left: TimeInterval, latch: TimeInterval) -> TimeInterval {
        max(left, pressStart + latch)
    }

    /// Recompute which regions are currently pressed based on the latest
    /// finger positions. Called from `updateCurrentPositions`.
    private func recomputePressedRegions(f0Active: Bool, f0X: Int, f0Y: Int,
                                         f1Active: Bool, f1X: Int, f1Y: Int) {
        guard !regions.isEmpty else {
            pressedRegions.removeAll()
            regionPressExpiry.removeAll()
            regionPressStart.removeAll()
            return
        }
        var held = Set<UUID>()
        let w = Double(surfaceWidth), h = Double(surfaceHeight)
        let now = ProcessInfo.processInfo.systemUptime
        // The working set (`shared`) holds the left trackpad's regions too,
        // so a preset keeps them; only this surface's own ones are pressed.
        for region in regions where (region.surface == 1) == (surface == 1) {
            if (f0Active && region.contains(normalizedX: Double(f0X) / w, y: Double(f0Y) / h))
                || (f1Active && region.contains(normalizedX: Double(f1X) / w, y: Double(f1Y) / h)) {
                held.insert(region.id)
            }
        }
        // A region under a finger stays pressed with no deadline: a finger
        // held still sends no new events, and a 40 ms expiry let go of the
        // region while it was still held. When the finger leaves, the short
        // latch runs from the start of the press, so a quick tap still
        // lasts a poll frame and a longer press lets go at once.
        for (id, expiry) in regionPressExpiry where expiry == .infinity && !held.contains(id) {
            regionPressExpiry[id] = Self.regionLatchEnd(pressStart: regionPressStart[id] ?? now, left: now,
                                                        latch: regionPressLatch)
            regionPressStart[id] = nil
        }
        for id in held {
            // A press begins when the finger arrives, also when it comes
            // back inside the latch of the press before.
            if regionPressExpiry[id] != .infinity { regionPressStart[id] = now }
            regionPressExpiry[id] = .infinity
        }
        var pressed = held
        for (id, expiry) in regionPressExpiry where expiry > now {
            pressed.insert(id)
        }
        regionPressExpiry = regionPressExpiry.filter { $0.value > now }
        pressedRegions = pressed
    }

    private func applyFinger(active: Bool, id: UInt8, x: Int, y: Int,
                             last: inout (id: UInt8, x: Int, y: Int)?,
                             delta: inout FingerDelta) {
        delta.active = active
        if !active {
            last = nil
            return
        }
        // Same finger as before? Accumulate delta. Otherwise reset baseline
        // so a finger-lift-and-replace doesn't produce a jump.
        if let prev = last, prev.id == id {
            delta.dx += Float(x - prev.x) * motionScaleX
            delta.dy += Float(y - prev.y)
        }
        last = (id, x, y)
    }

    /// Write the latest absolute positions to the public `currentF0`/`currentF1`
    /// slots so the calibration view can read them in real time.
    private func updateCurrentPositions(f0Active: Bool, f0X: Int, f0Y: Int,
                                        f1Active: Bool, f1X: Int, f1Y: Int) {
        // Compute per-update deltas vs the previous positions so the
        // gesture detector can see how much each finger moved during
        // this sample. Only the absolute values matter (magnitude), so
        // sign is dropped before the accumulator sums them in
        // updateGestureDetector.
        let f0PrevX = currentF0?.x ?? f0X
        let f0PrevY = currentF0?.y ?? f0Y
        let f1PrevX = currentF1?.x ?? f1X
        let f1PrevY = currentF1?.y ?? f1Y

        currentF0 = f0Active ? (f0X, f0Y) : nil
        currentF1 = f1Active ? (f1X, f1Y) : nil
        recomputePressedRegions(f0Active: f0Active, f0X: f0X, f0Y: f0Y,
                                f1Active: f1Active, f1X: f1X, f1Y: f1Y)

        let f0dx = f0Active ? Float(f0X - f0PrevX) : 0
        let f0dy = f0Active ? Float(f0Y - f0PrevY) : 0
        let f1dx = f1Active ? Float(f1X - f1PrevX) : 0
        let f1dy = f1Active ? Float(f1Y - f1PrevY) : 0
        updateGestureDetector(f0Active: f0Active, f0DX: f0dx, f0DY: f0dy,
                              f1Active: f1Active, f1DX: f1dx, f1DY: f1dy)
    }

}
