import SwiftUI
import GameController

/// Walks the user through calibrating motion (gyro + accelerometer) for a
/// specific controller. The flow:
///
///   1. Pick which connected controller to calibrate.
///   2. Place the controller on a flat surface, face up, perfectly still.
///   3. Tap Start. We average the gyro + accel for ~2 seconds and save
///      that as the controller's "zero" so the mapping engine can subtract
///      it from every incoming sample.
///
/// Once calibrated, presets that bind motion inputs use the corrected
/// values automatically. Calibrations are per-controller-identity and
/// persisted to Application Support, so users only do this once per
/// device.
struct MotionCalibrationView: View {
    @EnvironmentObject var controllerService: GameControllerService
    @Environment(\.dismiss) private var dismiss

    @State private var selectedKey: String?
    @State private var captureInProgress: Bool = false
    @State private var captureRemaining: Double = 0
    @State private var lastSavedKey: String?
    /// The pad moved during the last full calibration, so nothing was saved.
    @State private var captureMovedKey: String?
    @State private var captureSilentKey: String?
    /// Two-step calibration flow: first click reveals instructions
    /// (scrolls them into view), second click actually starts the
    /// capture. Prevents accidental calibration with the controller
    /// in a weird orientation.
    @State private var awaitingConfirmation: Bool = false
    /// Integrated orientation in radians, ticked at 30 Hz from the
    /// controller's gyro rates. Used to drive the 3D gyro model when the
    /// controller doesn't expose absolute attitude, so the model HOLDS
    /// its orientation after motion stops instead of snapping to neutral.
    /// Off the sheet's own state: as @State, every tick rebuilt the sheet.
    @StateObject private var integrator = MotionIntegrator()
    /// The active capture timer, retained so it can be invalidated if the view
    /// is dismissed mid-capture (otherwise it kept ticking and persisted an
    /// abandoned calibration).
    @State private var captureTimer: Timer?
    /// Re-zero section state. `rezeroButton` mirrors the persisted choice
    /// for the selected controller; while `listeningForRezeroButton` the
    /// 30 Hz tick assigns the first fresh press it sees. `observedSavedAt`
    /// is the calibration timestamp last shown, so a change (from the
    /// button, the Re-zero Now button, or a preset action) flashes a
    /// confirmation for a couple of seconds.
    @State private var rezeroButton: Int?
    @State private var listeningForRezeroButton = false
    @State private var pressedWhenListeningBegan: Set<Int> = []
    @State private var observedSavedAt: Date?
    @State private var rezeroFlashUntil: Date?
    /// The last Re-zero now found the pad moving: said on the row until
    /// the next try, not only to VoiceOver.
    @State private var rezeroMoved = false

    private let captureDuration: Double = 2.5

    var body: some View {
        // The same shape as the deadzone sheets: icon and title with the
        // actions on the right, one line of guidance, the picture, a rule,
        // then the settings. The sheet hugs its content.
        VStack(alignment: .leading, spacing: 14) {
            header

            Text("Sets the resting zero for the gyroscope and accelerometer so motion presets do not drift. Rest the controller on a flat surface first.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            controllerPicker

            HStack {
                Spacer(minLength: 0)
                model
                Spacer(minLength: 0)
            }

            readout

            Divider()

            rezeroRow
            rezeroButtonRow
            captureRow
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if selectedKey == nil, let first = motionCapableControllers.first {
                selectedKey = MotionCalibrationService.identityKey(for: first.controller)
            }
            controllerService.retainLiveInput("motion calibration")
            integrator.start { integrate() }
        }
        .onChange(of: listeningForRezeroButton) { _, armed in
            MappingEngine.editorListenerArmed = armed
        }
        .onDisappear {
            MappingEngine.editorListenerArmed = false
            controllerService.releaseLiveInput("motion calibration")
            integrator.stop()
            captureTimer?.invalidate()
            captureTimer = nil
            captureInProgress = false
        }
        // Reset the integrated orientation whenever the user picks a
        // different controller so the model starts from neutral on the
        // new device.
        .onChange(of: selectedKey) { _, key in
            integrator.reset()
            listeningForRezeroButton = false
            rezeroFlashUntil = nil
            rezeroMoved = false
            rezeroButton = key.flatMap { MotionCalibrationService.shared.rezeroButton(forKey: $0) }
            observedSavedAt = key.flatMap { MotionCalibrationService.shared.calibration(forKey: $0)?.savedAt }
        }
    }

    /// Ticks the integrated orientation at 30 Hz from the currently
    /// selected controller's gyro rates so the 3D model HOLDS its pose
    /// when the controller is still. Paused during capture so the model
    /// stays at flat for the duration of calibration.
    private func integrate() {
        // Follow the controller list: a pad that connects after the
        // sheet opens, or one whose serial arrives a moment late, is
        // picked up instead of leaving the sheet on nothing.
        if selectedControllerEntry == nil, let first = motionCapableControllers.first {
            selectedKey = MotionCalibrationService.identityKey(for: first.controller)
        }
        trackRezero()
        guard !captureInProgress,
              let entry = selectedControllerEntry,
              let motion = entry.controller.motion,
              motion.hasRotationRate else { return }
        let dt: Float = 1.0 / 30.0
        // Use drift-corrected rates so a resting controller's gyro bias
        // doesn't ramp the model to the +/-90 degree clamp, and apply a
        // small per-tick leak toward zero so any residual bias decays
        // instead of accumulating.
        let key = MotionCalibrationService.identityKey(for: entry.controller)
        let (gx, gy, gz) = MotionCalibrationService.shared.correctedGyro(
            x: Float(motion.rotationRate.x),
            y: Float(motion.rotationRate.y),
            z: Float(motion.rotationRate.z),
            forKey: key)
        // Yaw is the turn about gravity, as the engine and the Live
        // Visualizer read it; the pad's own Z rate turned the model the
        // other way here.
        let slot = controllerService.connectedControllers.firstIndex { $0 === entry.controller }
        let turn = slot.flatMap { controllerService.currentStates[$0]?.motion[.gyroZ] } ?? -gz
        integrator.advance(pitchRate: gx, yawRate: turn, rollRate: gy, dt: dt)
    }

    // MARK: - Selected controller

    /// Tuple for the controller currently selected in the picker. Drives the
    /// live readings panel and the start-capture flow.
    private var selectedControllerEntry: (slot: Int, controller: GCController, info: ControllerInfo)? {
        guard let key = selectedKey else { return nil }
        return motionCapableControllers.first(where: {
            MotionCalibrationService.identityKey(for: $0.controller) == key
        })
    }

    // MARK: - Live readings (diagnostic)

    /// Live numeric + bar readout of the controller's gyro + accelerometer.
    /// Lets the user verify motion is actually flowing BEFORE running
    /// calibration. If a gyro never moves the values here, the controller
    /// either doesn't expose motion or macOS isn't piping it through.
    /// Stand-in for the Quick Start tour's controller and the marketing
    /// captures. The real panel needs a GCMotion, which a synthetic
    /// controller cannot provide, so the sheet showed an empty band where
    /// the readings belong.
    #if DEBUG
    @State private var debugMotionTime: Double?
    #endif

    private func syntheticTime(_ date: Date) -> Double {
        #if DEBUG
        // inputconfig.debug.motiontime "<t>" holds the pose at that
        // moment, so the poster's model is the same in every run.
        if let debugMotionTime { return debugMotionTime }
        #endif
        return date.timeIntervalSinceReferenceDate
    }

    @ViewBuilder
    private var syntheticLiveReadings: some View {
        TimelineView(.periodic(from: Date(), by: 1.0 / 30.0)) { ctx in
            let t = syntheticTime(ctx.date)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.teal)
                    Text("Live sensor readings")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    availabilityBadge(label: "active", available: true)
                    availabilityBadge(label: "gyro", available: true)
                    availabilityBadge(label: "gravity", available: true)
                }
                GyroVisualizationView(
                    gyroX: Float(sin(t * 1.3)) * 0.8,
                    gyroY: Float(cos(t * 0.9)) * 0.8,
                    gyroZ: Float(sin(t * 0.6)) * 0.5,
                    rollAngle: Float(sin(t * 0.7)) * 0.35,
                    pitchAngle: Float(cos(t * 0.5)) * 0.30,
                    yawAngle: Float(sin(t * 0.4)) * 0.25)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// The 3D model, driven by the controller's attitude when it has one
    /// and by the integrated gyro otherwise, so it holds its pose at rest.
    @ViewBuilder
    private var model: some View {
        if let entry = selectedControllerEntry, let motion = entry.controller.motion {
            // Its own view, so the integrator's ticks redraw the model and
            // not the sheet around it.
            IntegratedMotionModel(motion: motion, integrator: integrator)
        } else if controllerService.tutorialFakeControllerActive {
            // The tour's controller moves the model too.
            syntheticLiveReadings
        } else {
            #if DEBUG
            if controllerService.debugMarketingFakeActive {
                syntheticLiveReadings
                    .onReceive(DistributedNotificationCenter.default().publisher(for: .init("inputconfig.debug.motiontime"))) { note in
                        debugMotionTime = Double((note.object as? String) ?? "")
                    }
            } else {
                noControllerNote
            }
            #else
            noControllerNote
            #endif
        }
    }

    private var noControllerNote: some View {
        Text("Connect a controller with motion sensors: a DualSense, DualSense Edge, DualShock 4, Switch Pro Controller or Joy-Con. A Steam Controller keeps its own zero: use Re-zero Motion or Reset gyroscope in the Live Visualizer.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .center)
    }

    /// One line of live numbers. The bars and the gravity and user
    /// acceleration rows are gone: three signed rates say whether the
    /// gyro is alive, which is all this line is for.
    /// A rate with its sign as a word, which a voice otherwise drops.
    static func spokenRate(_ v: Double) -> String {
        let n = abs(v).formatted(.number.precision(.fractionLength(2)))
        return v < 0 ? String(localized: "minus \(n)") : n
    }

    @ViewBuilder
    private var readout: some View {
        if let entry = selectedControllerEntry, let motion = entry.controller.motion {
            TimelineView(.periodic(from: Date(), by: 1.0 / 10.0)) { _ in
                HStack(spacing: 10) {
                    if motion.hasRotationRate {
                        Text("gyro").foregroundStyle(.secondary)
                        Text(String(format: "x %+.2f   y %+.2f   z %+.2f rad/s", locale: .current,
                                    motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z))
                            .monospacedDigit()
                            // Signs and the unit as words for VoiceOver.
                            .accessibilityLabel(String(localized: "x \(Self.spokenRate(motion.rotationRate.x)), y \(Self.spokenRate(motion.rotationRate.y)), z \(Self.spokenRate(motion.rotationRate.z)) radians per second"))
                    } else {
                        Text("The gyroscope is not reporting. Try a wired connection, or re-pair the controller.")
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    if motion.sensorsRequireManualActivation && !motion.sensorsActive {
                        Button("Activate sensors") { motion.sensorsActive = true }
                            .buttonStyle(.solidSecondaryCompact)
                    }
                }
                .font(.caption)
            }
        }
    }

    /// Convert the controller's quaternion attitude into Euler roll / pitch
    /// / yaw in radians. Same math as `GameControllerService.readControllerState`
    /// but inline here so the calibration view can drive the gyro
    /// visualization without going through the engine.
    private func attitudeEuler(motion: GCMotion) -> (roll: Float, pitch: Float, yaw: Float) {
        Self.attitudeEuler(motion: motion)
    }

    fileprivate static func attitudeEuler(motion: GCMotion) -> (roll: Float, pitch: Float, yaw: Float) {
        guard motion.hasAttitude else { return (0, 0, 0) }
        let q = motion.attitude
        let qx = Float(q.x), qy = Float(q.y), qz = Float(q.z), qw = Float(q.w)
        // Named as the gyro path names them: pitch is the turn about the
        // pad's X axis (nose up positive), roll the turn about Y (right
        // side down positive), yaw positive for a turn to the right.
        let pitch = atan2(2 * (qw * qx + qy * qz),
                          1 - 2 * (qx * qx + qy * qy))
        let rollArg = 2 * (qw * qy - qz * qx)
        let roll  = asin(max(-1, min(1, rollArg)))
        let yaw   = -atan2(2 * (qw * qz + qx * qy),
                           1 - 2 * (qy * qy + qz * qz))
        return (roll, pitch, yaw)
    }

    private func availabilityBadge(label: String, available: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: available ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(available ? .green : .red.opacity(0.6))
            Text(label)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    // MARK: - Re-zero

    /// The quick path. A full calibration averages a still controller for a
    /// few seconds; re-zero takes the reading this instant. The controller
    /// button makes it reachable mid-game without touching the Mac, and it
    /// belongs to the controller, not a preset, so it works with any preset
    /// running or none.
    /// Label, control, status: the row shape every setting uses.
    private var rezeroRow: some View {
        HStack(spacing: 12) {
            Text("Re-zero")
                .frame(minWidth: 120, alignment: .leading)
            Button("Re-zero now") { rezeroNow() }
                .buttonStyle(.solidSecondaryCompact)
                .disabled(selectedControllerEntry == nil || captureInProgress)
                // Whole in every language: the status beside it gives way.
                .fixedSize()
            if rezeroMoved {
                Text("It moved, nothing saved. Hold it still and try again.")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let until = rezeroFlashUntil, until > Date() {
                Label("Zeroed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.opacity)
            } else if let at = observedSavedAt {
                Text("last zeroed \(at.formatted(.relative(presentation: .named)))")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .font(.subheadline)
        .animation(.easeOut(duration: 0.18), value: rezeroFlashUntil)
    }

    private var rezeroButtonRow: some View {
        HStack(spacing: 12) {
            Text("Re-zero button")
                .frame(minWidth: 120, alignment: .leading)
            Menu {
                Button("None") { setRezeroButton(nil) }
                Divider()
                ForEach(rezeroButtonChoices, id: \.index) { choice in
                    Button {
                        setRezeroButton(choice.index)
                    } label: {
                        if choice.index == rezeroButton {
                            Label(choice.label, systemImage: "checkmark")
                        } else {
                            Text(choice.label)
                        }
                    }
                }
            } label: {
                Text(rezeroButton.map(rezeroButtonLabel) ?? String(localized: "None"))
            }
            .fixedSize()
            .accessibilityLabel("Re-zero button")
            .accessibilityValue(rezeroButton.map(rezeroButtonLabel) ?? String(localized: "None"))
            .accessibilityInputLabels([Text(rezeroButton.map(rezeroButtonLabel) ?? String(localized: "None")), Text("Re-zero button")])
            .disabled(selectedControllerEntry == nil)

            Button {
                if listeningForRezeroButton {
                    listeningForRezeroButton = false
                } else if let slot = selectedControllerEntry?.slot {
                    pressedWhenListeningBegan = Set(
                        (controllerService.currentStates[slot]?.buttons ?? [:])
                            .filter { $0.value > 0.5 }.keys)
                    listeningForRezeroButton = true
                }
            } label: {
                if listeningForRezeroButton {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.6)
                        Text("Press a button\u{2026}")
                    }
                } else {
                    Text("Press to assign")
                }
            }
            .buttonStyle(.solidSecondaryCompact)
            .disabled(selectedControllerEntry == nil)
            Spacer()
        }
        .font(.subheadline)
    }

    /// Start, with what to do beside it; the progress takes the same
    /// space while it runs, and the result the moment it is saved.
    private var captureRow: some View {
        HStack(spacing: 12) {
            Text("Full calibration")
                .frame(minWidth: 120, alignment: .leading)
            Button("Start") { startCapture() }
                .buttonStyle(.solidCompact)
                .disabled(selectedKey == nil || captureInProgress || !selectedGyroReports)
            if captureInProgress {
                ProgressView(value: 1 - (captureRemaining / captureDuration))
                    .frame(maxWidth: 160)
                Text("hold still, \(Int(ceil(captureRemaining))) s")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else if let key = lastSavedKey, key == selectedKey {
                Label("Saved", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let key = captureMovedKey, key == selectedKey {
                Label("It moved, nothing saved. Rest it flat and start again", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if let key = captureSilentKey, key == selectedKey {
                Label("The gyroscope is not reporting. Try a wired connection, or re-pair the controller.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else {
                Text("rest it flat and untouched for \(captureDuration, specifier: "%.1f") seconds")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .font(.subheadline)
    }

    private var rezeroButtonChoices: [(index: Int, label: String)] {
        // Named for the selected controller's family, on its numbering.
        let slot = selectedControllerEntry?.slot
        let family = slot.flatMap { controllerService.namingFamily(forSlot: $0) }
        let model = slot.map { controllerService.modelNames(forSlot: $0) } ?? .none
        var choices = ButtonNames.labels(for: family, model: model)
            .filter { ButtonNames.ownNumbering(family) || $0.index <= 12 }
        if let slot {
            for extra in controllerService.extraButtonsSnapshot(for: slot)
            where !choices.contains(where: { $0.index == extra.index }) {
                choices.append((extra.index, extra.label))
            }
        }
        return choices
    }

    private func rezeroButtonLabel(_ index: Int) -> String {
        rezeroButtonChoices.first(where: { $0.index == index })?.label ?? String(localized: "Button \(index)")
    }

    private func setRezeroButton(_ index: Int?) {
        guard let key = selectedKey else { return }
        rezeroButton = index
        listeningForRezeroButton = false
        MotionCalibrationService.shared.setRezeroButton(index, forKey: key)
    }

    private func rezeroNow() {
        guard let entry = selectedControllerEntry else { return }
        if controllerService.rezeroMotion(slot: entry.slot) {
            rezeroMoved = !controllerService.lastRezeroStoredZero
            // A stored zero is said by trackRezero when it sees the new
            // save; saying it here too cut the first one off.
            if !controllerService.lastRezeroStoredZero {
                AccessibilityNotification.Announcement(String(localized: "The controller was moving. Hold it still and try again")).post()
            }
        }
    }

    /// 30 Hz bookkeeping for the re-zero section: assign the button while
    /// listening, and flash a confirmation whenever the stored zero changes.
    private func trackRezero() {
        guard let key = selectedKey else { return }
        if listeningForRezeroButton, let slot = selectedControllerEntry?.slot {
            let pressed = (controllerService.currentStates[slot]?.buttons ?? [:])
                .filter { $0.value > 0.5 }.keys
            if let fresh = pressed.first(where: { !pressedWhenListeningBegan.contains($0) }) {
                setRezeroButton(fresh)
                AccessibilityNotification.Announcement(String(localized: "Re-zero button set to \(rezeroButtonLabel(fresh))")).post()
            } else {
                pressedWhenListeningBegan = Set(pressed)
            }
        }
        let savedAt = MotionCalibrationService.shared.calibration(forKey: key)?.savedAt
        if savedAt != observedSavedAt {
            observedSavedAt = savedAt
            // A zero that took, from any path, ends an earlier "It moved".
            if savedAt != nil { rezeroMoved = false }
            // Not for the zero drift learning seeds by itself on a resting
            // pad: nobody pressed anything.
            if savedAt != nil, !captureInProgress,
               MotionCalibrationService.shared.calibration(forKey: key)?.seededAutomatically != true {
                rezeroFlashUntil = Date().addingTimeInterval(2)
                AccessibilityNotification.Announcement(String(localized: "Motion re-zeroed")).post()
            }
        } else if let until = rezeroFlashUntil, until <= Date() {
            rezeroFlashUntil = nil
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Image(systemName: "gyroscope")
                .foregroundStyle(.tint)
            Text("Motion Calibration")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let key = selectedKey, MotionCalibrationService.shared.isCalibrated(forKey: key) {
                Button("Clear") {
                    MotionCalibrationService.shared.clear(forKey: key)
                    lastSavedKey = nil
                }
                .buttonStyle(.solidSecondaryCompact)
                .disabled(captureInProgress)
                .help("Forget this controller's stored zero")
            }
            Button {
                showingHelp.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.solidSecondaryCompact)
            .accessibilityLabel("Help")
            .help("How calibration works")
            .popover(isPresented: $showingHelp, arrowEdge: .bottom) { help }
            Button("Done") { dismiss() }
                .buttonStyle(.solidCompact)
                .keyboardShortcut(.defaultAction)
                .closesOnEscape { dismiss() }
        }
    }

    // MARK: - Controller picker

    private var motionCapableControllers: [(slot: Int, controller: GCController, info: ControllerInfo)] {
        var result: [(Int, GCController, ControllerInfo)] = []
        for (slot, controller) in controllerService.connectedControllers.enumerated() {
            if let info = controllerService.controllerDetails[slot], info.supportsMotion {
                result.append((slot, controller, info))
            }
        }
        return result
    }

    /// A controller's name in the picker, with its controller number when
    /// another connected pad has the same name.
    private func pickerName(_ entry: (slot: Int, controller: GCController, info: ControllerInfo),
                            in list: [(slot: Int, controller: GCController, info: ControllerInfo)]) -> String {
        let name = entry.controller.vendorName ?? String(localized: "Controller")
        let twins = list.filter { ($0.controller.vendorName ?? String(localized: "Controller")) == name }.count
        return twins > 1 ? String(localized: "\(name) (controller \(entry.slot + 1))") : name
    }

    /// The controller being calibrated, on the heading line: a name when
    /// there is one, a menu when there are several, and whether it has a
    /// stored zero.
    @ViewBuilder
    private var controllerPicker: some View {
        let list = motionCapableControllers
        if let entry = selectedControllerEntry ?? list.first {
            let key = MotionCalibrationService.identityKey(for: entry.controller)
            let calibrated = MotionCalibrationService.shared.isCalibrated(forKey: key)
            HStack(spacing: 6) {
                if list.count > 1 {
                    Menu {
                        ForEach(list, id: \.slot) { e in
                            Button(pickerName(e, in: list)) {
                                selectedKey = MotionCalibrationService.identityKey(for: e.controller)
                            }
                        }
                    } label: {
                        Text(pickerName(entry, in: list))
                    }
                    .fixedSize()
                } else {
                    Text(entry.controller.vendorName ?? String(localized: "Controller"))
                        .foregroundStyle(.secondary)
                }
                Circle().fill(calibrated ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text(calibrated ? String(localized: "calibrated") : String(localized: "not calibrated"))
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if controllerService.debugMarketingFakeActive {
            HStack(spacing: 6) {
                Text(controllerService.controllerNames[0] ?? String(localized: "Controller")).foregroundStyle(.secondary)
                Circle().fill(Color.green).frame(width: 7, height: 7)
                Text("calibrated").foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }

    @State private var showingHelp = false

    private var help: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Calibrating motion")
                .font(.headline)
            Text("Re-zero takes the controller's reading right now as its resting zero: quick, and enough whenever motion starts to drift. A button on the controller can do the same; rest the controller, press it, and a short pulse confirms it. A paddle or a button you never use is the usual home for it.")
            Text("Full calibration records the resting gyro and accelerometer for \(captureDuration, specifier: "%.1f") seconds. Put the controller on a flat, level surface, turn off rumble, and do not touch it until it finishes. The zero is saved for this controller and used by every motion preset.")
            Text("The readout should move when you turn the controller and settle near zero when it rests. If it reads exactly zero whatever you do, motion is not reaching the app: try a wired connection or re-pair over Bluetooth.")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 380)
    }

    // MARK: - Footer

    // MARK: - Capture logic

    private func startCapture() {
        guard let key = selectedKey,
              let entry = motionCapableControllers.first(where: { MotionCalibrationService.identityKey(for: $0.controller) == key }),
              let motion = entry.controller.motion else { return }

        captureInProgress = true
        captureRemaining = captureDuration
        integrator.captureSamples.removeAll(keepingCapacity: true)
        lastSavedKey = nil
        captureMovedKey = nil
        captureSilentKey = nil
        // A full calibration supersedes a re-zero that moved.
        rezeroMoved = false
        let hasAccel = motion.hasGravityAndUserAcceleration
        // Snap the 3D model to absolute flat at the start of calibration
        // so the user has a clear visual reference for what "flat" means.
        // The integrator loop (further down) keeps these at zero while
        // captureInProgress is true.
        integrator.reset()

        let start = Date()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { t in
            // The timer is on the main run loop. The controller's motion is
            // looked up each tick rather than carried into the closure; a
            // controller that left mid-capture adds no more samples and the
            // capture still finishes on time.
            MainActor.assumeIsolated {
                if let motion = motionCapableControllers.first(where: { MotionCalibrationService.identityKey(for: $0.controller) == key })?.controller.motion {
                    let s = SampleVector(
                        gx: motion.hasRotationRate ? Float(motion.rotationRate.x) : 0,
                        gy: motion.hasRotationRate ? Float(motion.rotationRate.y) : 0,
                        gz: motion.hasRotationRate ? Float(motion.rotationRate.z) : 0,
                        ax: hasAccel ? Float(motion.userAcceleration.x) : 0,
                        ay: hasAccel ? Float(motion.userAcceleration.y) : 0,
                        az: hasAccel ? Float(motion.userAcceleration.z) : 0
                    )
                    if [s.gx, s.gy, s.gz, s.ax, s.ay, s.az].allSatisfy(\.isFinite) {
                        integrator.captureSamples.append(s)
                    }
                }
                captureRemaining = max(0, captureDuration - Date().timeIntervalSince(start))
                if captureRemaining <= 0 {
                    captureTimer?.invalidate()
                    captureTimer = nil
                    finishCapture(key: key)
                }
            }
        }
        captureTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Whether the selected controller's gyro reports at all. A capture
    /// with no gyro would store zeros and read as calibrated.
    private var selectedGyroReports: Bool {
        guard let key = selectedKey,
              let motion = motionCapableControllers.first(where: { MotionCalibrationService.identityKey(for: $0.controller) == key })?.controller.motion else { return false }
        return motion.hasRotationRate
    }

    private func finishCapture(key: String) {
        defer {
            captureInProgress = false
            captureRemaining = 0
        }
        let captureSamples = integrator.captureSamples
        // Every gyro sample exactly zero is a gyro that stopped reporting
        // during the capture, not a perfectly still pad; none at all, a pad
        // that left.
        if captureSamples.allSatisfy({ $0.gx == 0 && $0.gy == 0 && $0.gz == 0 }) {
            captureSilentKey = key
            AccessibilityNotification.Announcement(String(localized: "The gyroscope is not reporting. Try a wired connection, or re-pair the controller.")).post()
            return
        }
        let n = Float(captureSamples.count)
        let gx = captureSamples.map(\.gx).reduce(0, +) / n
        let gy = captureSamples.map(\.gy).reduce(0, +) / n
        let gz = captureSamples.map(\.gz).reduce(0, +) / n
        let ax = captureSamples.map(\.ax).reduce(0, +) / n
        let ay = captureSamples.map(\.ay).reduce(0, +) / n
        let az = captureSamples.map(\.az).reduce(0, +) / n
        // A resting pad's gyro wanders by hundredths of a radian per
        // second. A sample far from the mean means it was picked up or
        // bumped, and averaging that in would store the movement as rest.
        let moved = captureSamples.contains { s in
            abs(s.gx - gx) > 0.15 || abs(s.gy - gy) > 0.15 || abs(s.gz - gz) > 0.15
        }
        if moved {
            captureMovedKey = key
            AccessibilityNotification.Announcement(String(localized: "The controller moved, so nothing was saved. Rest it flat and start again")).post()
            return
        }
        let cal = MotionCalibration(
            controllerKey: key,
            gyroDriftX: gx, gyroDriftY: gy, gyroDriftZ: gz,
            accelDriftX: ax, accelDriftY: ay, accelDriftZ: az,
            savedAt: Date()
        )
        MotionCalibrationService.shared.save(cal)
        lastSavedKey = key
        observedSavedAt = cal.savedAt
        AccessibilityNotification.Announcement(String(localized: "Motion calibration saved")).post()
    }
}

/// One gyro or accelerometer reading taken during a capture.
private struct SampleVector {
    var gx: Float; var gy: Float; var gz: Float
    var ax: Float; var ay: Float; var az: Float
}

/// The orientation the sheet's 3D model follows when the pad has no
/// attitude of its own, integrated from its gyro rates on a 30 Hz timer
/// held here, and the samples a capture collects. Only the model view
/// observes it, so a tick redraws the model and not the whole sheet.
@MainActor
private final class MotionIntegrator: ObservableObject {
    @Published private(set) var pitch: Float = 0
    @Published private(set) var yaw: Float = 0
    @Published private(set) var roll: Float = 0
    var captureSamples: [SampleVector] = []
    private var timer: Timer?
    /// Held here and reached through a weak self, so the timer never
    /// retains the sheet that owns this object.
    private var onTick: (@Sendable @MainActor () -> Void)?

    /// The owning sheet releases this on the main thread, where the
    /// timer was scheduled.
    deinit { MainActor.assumeIsolated { timer?.invalidate() } }

    /// Runs `onTick` at 30 Hz, on the main thread the timer fires on.
    func start(_ onTick: @escaping @Sendable @MainActor () -> Void) {
        timer?.invalidate()
        self.onTick = onTick
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick?() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        onTick = nil
    }

    /// Use drift-corrected rates so a resting controller's gyro bias
    /// doesn't ramp the model to the +/-90 degree clamp, and apply a
    /// small per-tick leak toward zero so any residual bias decays
    /// instead of accumulating.
    func advance(pitchRate: Float, yawRate: Float, rollRate: Float, dt: Float) {
        pitch = max(-(.pi / 2), min(.pi / 2, (pitch + pitchRate * dt) * 0.98))
        yaw   = max(-(.pi / 2), min(.pi / 2, (yaw + yawRate * dt) * 0.98))
        roll  = max(-(.pi / 2), min(.pi / 2, (roll + rollRate * dt) * 0.98))
    }

    func reset() {
        pitch = 0
        yaw = 0
        roll = 0
    }
}

/// The 3D model driven by a connected pad: its attitude when it has one,
/// the integrated gyro otherwise.
private struct IntegratedMotionModel: View {
    let motion: GCMotion
    @ObservedObject var integrator: MotionIntegrator

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1.0 / 30.0)) { _ in
            let gx = motion.hasRotationRate ? Float(motion.rotationRate.x) : 0
            let gy = motion.hasRotationRate ? Float(motion.rotationRate.y) : 0
            let gz = motion.hasRotationRate ? Float(motion.rotationRate.z) : 0
            let attitude = motion.hasAttitude ? MotionCalibrationView.attitudeEuler(motion: motion) : nil
            GyroVisualizationView(
                gyroX: gx, gyroY: gy, gyroZ: gz,
                rollAngle: attitude?.roll ?? integrator.roll,
                pitchAngle: attitude?.pitch ?? integrator.pitch,
                yawAngle: attitude?.yaw ?? integrator.yaw,
                mode: .model
            )
        }
    }
}
