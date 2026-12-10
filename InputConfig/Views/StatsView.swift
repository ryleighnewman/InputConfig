import SwiftUI
import Charts

/// One tile's worth of detail. Each tile in the grid is a `StatTileView`
/// built from one of these, and clicking it opens a `StatDetailPopover`.
struct StatDetail: Identifiable {
    let id = UUID()
    let icon: String
    let tint: Color
    let value: String
    let label: String
    /// Plain-English explanation of what the number actually counts. Shown
    /// in the detail popover so the user understands how each metric is
    /// gathered.
    let explanation: String
    /// Optional related rows ("see also") for richer drill-downs.
    var related: [(label: String, value: String)] = []
    /// Top inputs leaderboard (button presses / axis flicks / etc.). Drawn
    /// as a mini horizontal-bar chart inside the detail popover.
    var topInputs: [(key: String, count: Int)]? = nil
    /// Top presets leaderboard.
    var topPresets: [(name: String, count: Int)]? = nil
    /// Top controllers leaderboard (seconds-of-connection per device).
    var topControllers: [(name: String, seconds: TimeInterval)]? = nil
    /// 14-day connection history in seconds-per-day, oldest first. Drawn
    /// as a sparkline / bar chart for tiles where it makes sense.
    var last14Days: [TimeInterval]? = nil
}

/// Lifetime statistics dashboard. Opened from the round chart icon in the
/// main window toolbar. Everything shown here is local; no telemetry leaves
/// the device.
struct StatsView: View {
    /// The donut grows with Text Size, so its total fits in the hole.
    @Environment(\.appTextScale) private var appTextScale
    @StateObject private var service: StatsServiceRef = StatsServiceRef()
    @Environment(\.dismiss) private var dismiss
    @State private var showResetConfirmation = false
    /// Kept sampling while the dashboard is open. Not observed here: its
    /// 1 Hz publish re-ran the whole dashboard (tiles, both charts, every
    /// card) for the one power row, which PowerSessionCard observes alone.
    private let sysStats = SystemStatsService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 22)
                .padding(.top, 22)
                .padding(.bottom, 6)

            // ScrollView sits flush against the sheet edges so the scroll
            // bar tracks against the outer edge of the window, not inset
            // by the sheet's padding. The content keeps a top inset of its
            // own: flush against the clip edge, the first row of tiles lost
            // its top edge, its keyboard focus ring, and its hover lift.
            ScrollView {
                VStack(alignment: .leading, spacing: Metrics.gap) {
                    tileGrid
                    HStack(alignment: .top, spacing: Metrics.gap) {
                        glassCard("Favorite presets") { presetsChart }
                        glassCard("Most-pressed inputs") { inputsSection }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    glassCard("Last 14 days", trailing: busiestDayText) { timelineChart }
                    HStack(alignment: .top, spacing: Metrics.gap) {
                        glassCard("Time per controller") { controllersSection }
                        glassCard("Output mix") { outputsChart }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    glassCard("This session", trailing: String(localized: "Energy is an estimate")) { PowerSessionCard() }
                }
                .padding(.horizontal, 22)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }

            Divider()

            HStack {
                Button(role: .destructive) {
                    showResetConfirmation = true
                } label: {
                    Label("Reset Statistics", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(SolidButton(tint: .red, prominent: false, size: .compact))
                .foregroundStyle(.red)
                Spacer()
                Button("Close") { dismiss() }
                    .buttonStyle(.solidSecondary)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        // Shorter on a small screen: the cards scroll, so the Reset and
        // Close row stays above the Dock.
        .frame(width: 780, height: Metrics.sheetHeight(ideal: 740, floor: 480))
        // The app's layered icon look, set here too so every icon in the
        // sheet and its popovers draws its secondary layers translucent.
        .symbolRenderingMode(.hierarchical)
        .onAppear { sysStats.retain() }
        .onDisappear { sysStats.release() }
        .confirmationDialog("Reset all statistics?",
                            isPresented: $showResetConfirmation,
                            titleVisibility: .visible) {
            Button("Reset Everything", role: .destructive) {
                StatsService.shared.resetAll()
                service.refresh()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Lifetime counters, daily logs, and per-preset history will all return to zero. This cannot be undone.")
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 26))
                .iconTint(Color.accentColor)
                .frame(width: 44, height: 44)
                .liquidGlass(in: Circle(), tint: Color.accentColor.opacity(0.25))
                .accessibilityHidden(true)
            Text("Statistics")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer()
        }
    }

    // MARK: - Tiles

    private struct TileSpec {
        let detail: StatDetail
        let subline: String
        let count: Double
        let alwaysShown: Bool
    }

    /// The sheet is a fixed width, so the tiles are always four across.
    private static let tileColumns = 4

    /// Tiles for the counters that have something to show. A counter still
    /// at zero gets no tile, so there is never a wall of zeros, except the
    /// few that finish the last row: the grid never looks one box short.
    private var tileGrid: some View {
        let specs = tileSpecs
        let live = specs.filter { $0.alwaysShown || $0.count > 0 }
        let open = (Self.tileColumns - live.count % Self.tileColumns) % Self.tileColumns
        let fillers = Set(specs.filter { !$0.alwaysShown && $0.count <= 0 }.prefix(open).map(\.detail.label))
        let shown = specs.filter { $0.alwaysShown || $0.count > 0 || fillers.contains($0.detail.label) }
        return EvenTileGrid(columns: Self.tileColumns, spacing: 10) {
            ForEach(shown, id: \.detail.label) { spec in
                StatTileView(detail: spec.detail, subline: spec.subline)
            }
        }
    }

    private var tileSpecs: [TileSpec] {
        let s = service.stats
        // Helpers shared across multiple tiles so each detail sheet can
        // surface real breakdowns instead of a static explanation.
        let topInputs = service.topInputs.prefix(5).map { (key: $0.key, count: $0.count) }
        let topPresets = service.topPresets.prefix(5).map { (name: $0.name, count: $0.count) }
        let topCtrls = service.topControllers.prefix(5).map { (name: $0.name, seconds: $0.time) }
        let last14 = service.last14DaysConnected.map(\.seconds)
        let activeMinutes = s.totalEngineRunningTime / 60
        func perMinute(_ n: Int) -> String {
            activeMinutes >= 1 ? String(localized: "\(bigNumber(Int(Double(n) / activeMinutes))) per active minute") : String(localized: "per active minute soon")
        }
        let meters = Double(s.totalMouseMotionPixels) / 96.0 * 0.0254

        return [
            TileSpec(detail: StatDetail(
                icon: "gamecontroller.fill", tint: .blue,
                value: timeShort(s.totalConnectedTime),
                label: String(localized: "Time with a controller"),
                explanation: String(localized: "Cumulative time any controller has been plugged in or paired since you first launched the app."),
                related: [
                    (String(localized: "Days tracked"), "\(service.daysTracked)"),
                    (String(localized: "Average per day"), service.daysTracked > 0
                        ? timeShort(s.totalConnectedTime / Double(service.daysTracked))
                        : "-")
                ],
                topControllers: topCtrls,
                last14Days: last14),
                subline: service.daysTracked > 0 ? String(localized: "\(timeShort(s.totalConnectedTime / Double(service.daysTracked))) a day on average") : "",
                count: s.totalConnectedTime, alwaysShown: true),
            TileSpec(detail: StatDetail(
                icon: "play.fill", tint: .green,
                value: timeShort(s.totalEngineRunningTime),
                label: String(localized: "Time with a preset active"),
                explanation: String(localized: "Total time the mapping engine has been running with a preset active and firing outputs."),
                related: [
                    (String(localized: "Activations"), "\(s.presetActivationCount)"),
                    (String(localized: "Average per activation"), s.presetActivationCount > 0
                        ? timeShort(s.totalEngineRunningTime / Double(s.presetActivationCount))
                        : "-"),
                    (String(localized: "Connected vs active"),
                        s.totalConnectedTime > 0
                        ? DeadzoneCalibrationView.percent(min(1, s.totalEngineRunningTime / s.totalConnectedTime), decimals: 1)
                        : "-")
                ],
                topPresets: topPresets),
                subline: s.totalConnectedTime > 0
                    ? String(localized: "\(Int(min(100, s.totalEngineRunningTime / s.totalConnectedTime * 100).rounded()))% of connected time") : "",
                count: s.totalEngineRunningTime, alwaysShown: true),
            TileSpec(detail: StatDetail(
                icon: "hand.point.up.left.fill", tint: .orange,
                value: bigNumber(s.totalButtonPresses),
                label: String(localized: "Button presses"),
                explanation: String(localized: "Every controller button press counts, across every preset and every controller. Hat / D-pad direction changes count too."),
                related: [
                    (String(localized: "Average per minute (active)"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalButtonPresses) / (s.totalEngineRunningTime / 60)))
                        : "-")
                ],
                topInputs: topInputs),
                subline: perMinute(s.totalButtonPresses),
                count: Double(s.totalButtonPresses), alwaysShown: true),
            TileSpec(detail: StatDetail(
                icon: "arrowtriangle.up.fill", tint: .red,
                value: "\(s.presetActivationCount)",
                label: String(localized: "Preset activations"),
                explanation: String(localized: "Number of distinct times you've turned a preset on. Toggling off then back on counts as a fresh activation."),
                topPresets: topPresets),
                subline: service.topPresets.first.map { String(localized: "Most often \(ShippedText.t($0.name))") } ?? "",
                count: Double(s.presetActivationCount), alwaysShown: true),
            TileSpec(detail: StatDetail(
                icon: "square.stack.3d.up.fill", tint: .brown,
                value: "\(s.presetActivationCountByName.count)",
                label: String(localized: "Presets used"),
                explanation: String(localized: "How many different presets you have turned on at least once."),
                topPresets: topPresets),
                subline: s.presetTimeByName.max { $0.value < $1.value }
                    .map { String(localized: "Most time in \(ShippedText.t($0.key))") } ?? "",
                count: Double(s.presetActivationCountByName.count), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "keyboard.fill", tint: .indigo,
                value: bigNumber(s.totalKeyPresses),
                label: String(localized: "Keystrokes sent"),
                explanation: String(localized: "Number of key outputs the engine has fired. A press and its release count once; a row with several keys counts each one."),
                related: [
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalKeyPresses) / (s.totalEngineRunningTime / 60)))
                        : "-"),
                    (String(localized: "Per button press"), s.totalButtonPresses > 0
                        ? String(format: "%.2fx", locale: .current, Double(s.totalKeyPresses) / Double(s.totalButtonPresses))
                        : "-")
                ]),
                subline: perMinute(s.totalKeyPresses),
                count: Double(s.totalKeyPresses), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "cursorarrow.click.2", tint: .pink,
                value: bigNumber(s.totalMouseClicks),
                label: String(localized: "Mouse clicks sent"),
                explanation: String(localized: "Mouse-button outputs the engine has fired: left, right, middle, and other buttons. A press and its release count once."),
                related: [
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalMouseClicks) / (s.totalEngineRunningTime / 60)))
                        : "-")
                ]),
                subline: perMinute(s.totalMouseClicks),
                count: Double(s.totalMouseClicks), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "cursorarrow.motionlines", tint: .teal,
                // The unit in the app's language, as energy is.
                value: meters >= 1000
                    ? Measurement(value: meters / 1000, unit: UnitLength.kilometers).formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(2))))
                    : Measurement(value: meters, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1)))),
                label: String(localized: "Pointer travel"),
                explanation: String(localized: "How far the engine has moved the cursor, measured as pixels on a 96 dpi screen. Stick aim, gyro aim, and touchpad mouse all contribute."),
                related: [
                    (String(localized: "Pixels"), bigNumber(s.totalMouseMotionPixels)),
                    (String(localized: "Inches (96 dpi)"), String(format: "%.1f\"", locale: .current, Double(s.totalMouseMotionPixels) / 96.0)),
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? String(localized: "\(bigNumber(Int(Double(s.totalMouseMotionPixels) / (s.totalEngineRunningTime / 60)))) px")
                        : "-")
                ]),
                subline: String(localized: "\(bigNumber(s.totalMouseMotionPixels)) pixels at 96 dpi"),
                count: Double(s.totalMouseMotionPixels), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "scroll.fill", tint: .mint,
                value: bigNumber(s.totalScrollTicks),
                label: String(localized: "Scroll ticks"),
                explanation: String(localized: "Vertical and horizontal scroll steps the engine has sent."),
                related: [
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalScrollTicks) / (s.totalEngineRunningTime / 60)))
                        : "-")
                ]),
                subline: perMinute(s.totalScrollTicks),
                count: Double(s.totalScrollTicks), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "music.note", tint: .purple,
                value: bigNumber(s.totalMidiEvents),
                label: String(localized: "MIDI events sent"),
                explanation: String(localized: "Note-on, note-off, CC, pitch-bend, program change: every event sent to the virtual MIDI source counts."),
                related: [
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalMidiEvents) / (s.totalEngineRunningTime / 60)))
                        : "-")
                ]),
                subline: perMinute(s.totalMidiEvents),
                count: Double(s.totalMidiEvents), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "rectangle.and.hand.point.up.left.fill", tint: .cyan,
                value: bigNumber(s.totalTouchpadFingerEvents),
                label: String(localized: "Touchpad finger updates"),
                explanation: String(localized: "Each new finger position reported by a DualSense or DualShock 4 touchpad counts as one update. Long sliding gestures generate many."),
                related: [
                    (String(localized: "Per minute active"), s.totalEngineRunningTime > 60
                        ? bigNumber(Int(Double(s.totalTouchpadFingerEvents) / (s.totalEngineRunningTime / 60)))
                        : "-")
                ]),
                subline: perMinute(s.totalTouchpadFingerEvents),
                count: Double(s.totalTouchpadFingerEvents), alwaysShown: false),
            TileSpec(detail: StatDetail(
                icon: "bolt.fill", tint: .yellow,
                value: bigNumber(s.totalMacroExecutions),
                label: String(localized: "Macros run"),
                explanation: String(localized: "Number of times a macro binding has fired. Each macro chain counts once regardless of how many steps it contains."),
                related: [
                    (String(localized: "Per activation"), s.presetActivationCount > 0
                        ? String(format: "%.2f", locale: .current, Double(s.totalMacroExecutions) / Double(s.presetActivationCount))
                        : "-")
                ]),
                subline: s.presetActivationCount > 0
                    ? String(format: String(localized: "%.1f per activation"), locale: .current, Double(s.totalMacroExecutions) / Double(s.presetActivationCount)) : "",
                count: Double(s.totalMacroExecutions), alwaysShown: false),
        ]
    }

    // MARK: - Cards / Sections

    /// A section on its own glass card, the app's one card surface.
    private func glassCard<Content: View>(_ title: LocalizedStringKey, trailing: String? = nil,
                                          @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let trailing, !trailing.isEmpty {
                    Text(trailing)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            content()
            Spacer(minLength: 0)
        }
        .padding(Metrics.cardPad)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .liquidGlass(in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    }

    @ViewBuilder
    private var presetsChart: some View {
        let top = service.topPresets
        if top.isEmpty {
            emptyHint("Activate a preset to start tracking.")
        } else {
            let maxCount = max(1, top.first?.count ?? 1)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(top.enumerated()), id: \.element.name) { i, row in
                    leaderboardRow(rank: i + 1, icon: nil, iconColor: .green,
                                   label: ShippedText.t(row.name), count: row.count,
                                   maxCount: maxCount, barTint: .green)
                }
            }
        }
    }

    @ViewBuilder
    private var inputsSection: some View {
        let top = Array(service.topInputs.prefix(5))
        if top.isEmpty {
            emptyHint("Push a button on your controller while a preset is active to start tracking.")
        } else {
            let maxCount = max(1, top.first?.count ?? 1)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array(top.enumerated()), id: \.element.key) { i, row in
                    leaderboardRow(rank: i + 1, icon: iconForInputKey(row.key), iconColor: .orange,
                                   label: prettyInputLabel(row.key), count: row.count,
                                   maxCount: maxCount, barTint: .orange)
                }
            }
        }
    }

    /// One leaderboard row: rank, optional icon, the name, its count, and a
    /// thin bar under the name sized by its share of the leader.
    private func leaderboardRow(rank: Int,
                                icon: String?,
                                iconColor: Color,
                                label: String,
                                count: Int,
                                maxCount: Int,
                                barTint: Color) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text("\(rank)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(rank == 1 ? AnyShapeStyle(barTint) : AnyShapeStyle(.hint))
                .frame(width: 14, alignment: .trailing)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let icon {
                        StatIconBadge(icon: icon, tint: iconColor, diameter: 18)
                    }
                    Text(label)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Text("\(count)\u{00D7}")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(barTint.opacity(0.8))
                            .frame(width: max(3, CGFloat(Double(count) / Double(maxCount)) * geo.size.width))
                    }
                }
                .frame(height: 4)
                .accessibilityHidden(true)
            }
        }
        // The whole name on hover, since a long one is cut to one line.
        .help("\(label): \(count)\u{00D7}")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Number \(rank), \(label)")
        .accessibilityValue(count == 1 ? String(localized: "1 time") : String(localized: "\(count) times"))
    }

    @ViewBuilder
    private var controllersSection: some View {
        let top = service.topControllers
        if top.isEmpty {
            emptyHint("Connect a controller and use it for a while.")
        } else {
            let total = max(1, top.reduce(0) { $0 + $1.time })
            VStack(alignment: .leading, spacing: 10) {
                ForEach(top, id: \.name) { row in
                    let conns = service.stats.controllerConnectionCount[row.name] ?? 0
                    let share = row.time / total
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            StatIconBadge(icon: "gamecontroller.fill", tint: .blue, diameter: 18)
                            Text(row.name)
                                .font(.callout)
                                .lineLimit(1)
                                .help(row.name)
                            Spacer(minLength: 4)
                            Text(timeShort(row.time))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.08))
                                    Capsule().fill(Color.blue.opacity(0.75))
                                        .frame(width: max(3, CGFloat(share) * geo.size.width))
                                }
                            }
                            .frame(height: 4)
                            Text(conns == 1 ? String(localized: "1 connection") : String(localized: "\(conns) connections"))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.hint)
                                .fixedSize()
                        }
                        .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.name)
                    .accessibilityValue(conns == 1
                        ? String(localized: "\(timeShort(row.time)), \(Int((share * 100).rounded())) percent, 1 connection")
                        : String(localized: "\(timeShort(row.time)), \(Int((share * 100).rounded())) percent, \(conns) connections"))
                }
            }
        }
    }

    /// "Busiest: Sep 28, 59m", for the 14-day card's corner.
    private var busiestDayText: String? {
        guard let best = service.last14DaysConnected.max(by: { $0.seconds < $1.seconds }),
              best.seconds > 0 else { return nil }
        return String(localized: "Busiest: \(best.date.formatted(.dateTime.month(.abbreviated).day())), \(timeShort(best.seconds))")
    }

    @ViewBuilder
    private var timelineChart: some View {
        let days = service.last14DaysConnected
        let secs = days.map(\.seconds)
        let total = secs.reduce(0, +)
        let peak = secs.max() ?? 0
        let activeDays = secs.filter { $0 > 0 }.count
        let average = activeDays > 0 ? total / Double(activeDays) : 0
        Chart {
            ForEach(days, id: \.date) { day in
                BarMark(
                    x: .value("Day", day.date, unit: .day),
                    y: .value("Seconds", day.seconds)
                )
                .foregroundStyle(day.seconds > 0
                                 ? Color.accentColor.opacity(0.8)
                                 : Color.primary.opacity(0.1))
                // Each day for VoiceOver's chart navigation and Audio Graph.
                .accessibilityLabel(day.date.formatted(.dateTime.month().day()))
                .accessibilityValue(timeShort(day.seconds))
                .cornerRadius(4)
            }
            if activeDays > 1 {
                RuleMark(y: .value("Average", average))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .foregroundStyle(Color.secondary)
                    .annotation(position: .top, alignment: .leading) {
                        Text("average \(timeShort(average))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Controller connection over the last 14 days")
        .accessibilityValue(activeDays == 1
                            ? String(localized: "\(timeShort(total)) total across 1 active day, busiest day \(timeShort(peak))")
                            : String(localized: "\(timeShort(total)) total across \(activeDays) active days, busiest day \(timeShort(peak))"))
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: 2)) { value in
                // A Text, so the app's Text Size reaches the dates too.
                AxisValueLabel(centered: true) {
                    if let day = value.as(Date.self) {
                        Text(day, format: .dateTime.day().month(.abbreviated))
                            .font(.caption2)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel {
                    if let secs = value.as(Double.self) {
                        Text(timeShort(secs))
                            .font(.caption2)
                    }
                }
            }
        }
        .frame(height: 130)
    }

    @ViewBuilder
    private var outputsChart: some View {
        let s = service.stats
        let slices: [(name: String, count: Int, color: Color)] = [
            (String(localized: "Keystrokes"),       s.totalKeyPresses,        .indigo),
            (String(localized: "Mouse clicks"),     s.totalMouseClicks,       .pink),
            (String(localized: "MIDI events"),      s.totalMidiEvents,        .purple),
            (String(localized: "Scroll ticks"),     s.totalScrollTicks,       .mint),
            (String(localized: "Macros"),           s.totalMacroExecutions,   .yellow),
            (String(localized: "Virtual Controller"), s.totalVirtualControllerPresses, .orange),
        ]
        let nonZero = slices.filter { $0.count > 0 }
        if nonZero.isEmpty {
            emptyHint("Fire some outputs while a preset is running to see your mix.")
        } else {
            let total = max(1, nonZero.reduce(0) { $0 + $1.count })
            HStack(alignment: .center, spacing: 14) {
                // Donut chart, one sector per output kind, total in the hole.
                Chart(nonZero, id: \.name) { slice in
                    SectorMark(
                        angle: .value("Count", slice.count),
                        innerRadius: .ratio(0.62),
                        angularInset: 1.5
                    )
                    .cornerRadius(3)
                    .foregroundStyle(slice.color.opacity(0.85))
                }
                .chartBackground { _ in
                    VStack(spacing: 0) {
                        Text(bigNumber(total))
                            .font(.headline.monospacedDigit())
                        Text("outputs")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 104 * max(1, appTextScale), height: 104 * max(1, appTextScale))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Output mix")
                .accessibilityValue(nonZero
                    .map { String(localized: "\($0.name) \(Self.share($0.count, of: total))") }
                    .joined(separator: ", "))

                // Legend with raw counts.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(nonZero, id: \.name) { slice in
                        HStack(spacing: 7) {
                            Circle().fill(slice.color.opacity(0.85)).frame(width: 8, height: 8)
                                .accessibilityHidden(true)
                            Text(slice.name)
                                .font(.callout)
                            Spacer(minLength: 4)
                            Text(Self.share(slice.count, of: total))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        // "Keystrokes: 1,234": the label keeps its own case in every language.
                        .help(String(localized: "\(slice.name): \(slice.count.formatted())"))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(slice.name)
                        .accessibilityValue("\(slice.count), \(Self.share(slice.count, of: total))")
                    }
                }
            }
        }
    }

    // MARK: - Format helpers

    /// A share as a whole percent, with "<1%" for a small share that is
    /// not zero, so a used output never reads as 0%.
    private static func share(_ count: Int, of total: Int) -> String {
        let pct = Double(count) / Double(max(1, total)) * 100
        if count > 0 && pct < 1 { return "<" + DeadzoneCalibrationView.percent(0.01) }
        return DeadzoneCalibrationView.percent((pct.rounded()) / 100)
    }

    /// 12.3K, 1.2M in English; the app's language's own short forms.
    private func bigNumber(_ n: Int) -> String {
        Double(n).formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
    }

    private func timeShort(_ seconds: TimeInterval) -> String { DurationText.short(seconds) }

    private func emptyHint(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.hint)
    }

    private func iconForInputKey(_ key: String) -> String {
        if key.hasPrefix("btn") { return "circle.fill" }
        if key.hasPrefix("axi") { return "arrow.left.and.right" }
        if key.hasPrefix("hat") { return "arrow.up.and.down.and.arrow.left.and.right" }
        if key.hasPrefix("tpd") { return "hand.point.up.left.fill" }
        if key.hasPrefix("tpr") { return "rectangle.dashed" }
        if key.hasPrefix("mtn") { return "gyroscope" }
        // Every other input kind by its own symbol, not a question mark.
        let more: [(String, String)] = [("ekb", "keyboard"), ("ems", "computermouse"), ("mid", "pianokeys"),
                                         ("crg", "rectangle.dashed"), ("srg", "rectangle.dashed"), ("spx", "eyedropper"),
                                         ("stx", "text.viewfinder"), ("vph", "mic"), ("bsq", "list.number"),
                                         ("ksq", "list.number"), ("tpg", "hand.draw"), ("cht", "gamecontroller"),
                                         ("sgs", "arrow.triangle.turn.up.right.circle")]
        if let hit = more.first(where: { key.hasPrefix($0.0) }) { return hit.1 }
        return "questionmark"
    }

    /// "Left stick up" rather than "Axis 1 -": the standard gamepad's own
    /// control names, then the input's generic name.
    private func prettyInputLabel(_ key: String) -> String { Self.inputLabel(key) }

    /// A stats key named for people: a chord row's key ("btn 0+btn 4") is
    /// each control's name joined with " + ", not the raw text.
    static func inputLabel(_ key: String) -> String {
        let parts = key.components(separatedBy: "+").reduce(into: [String]()) { out, piece in
            // A part's own text never holds "+xxx ", so a "+" before a
            // three-letter prefix and a space starts the next control.
            if let last = out.last, piece.range(of: "^[a-z]{3} ", options: .regularExpression) == nil {
                out[out.count - 1] = last + "+" + piece
            } else {
                out.append(piece)
            }
        }
        return parts.map { friendlyNames[$0] ?? InputEvent.parse($0)?.displayName ?? $0 }.joined(separator: " + ")
    }

    static let friendlyNames: [String: String] = {
        var names: [String: String] = [:]
        for c in ControllerScaffold.standardGamepad() { names[c.input] = c.name }
        return names
    }()
}

/// Thin observable wrapper around the singleton StatsService so the view
/// re-renders when its `@Published stats` changes. We can't observe the
/// singleton directly from `@StateObject` since it's nonisolated-unsafe, so
/// we mirror its state into this proxy.
@MainActor
final class StatsServiceRef: ObservableObject {
    @Published var stats: StatsService.PersistentStats
    @Published var topPresets: [(name: String, count: Int)]
    @Published var topInputs: [(key: String, count: Int)]
    @Published var topControllers: [(name: String, time: TimeInterval)]
    @Published var daysTracked: Int
    @Published var last14DaysConnected: [(date: Date, seconds: TimeInterval)]

    private nonisolated(unsafe) var timer: Timer?

    init() {
        let svc = StatsService.shared
        self.stats = svc.stats
        self.topPresets = svc.topPresets
        self.topInputs = svc.topInputs
        self.topControllers = svc.topControllers
        self.daysTracked = svc.daysTracked
        self.last14DaysConnected = svc.last14DaysConnected
        // Refresh once per second while the view is on screen.
        self.timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        if let t = self.timer { RunLoop.main.add(t, forMode: .common) }
    }

    deinit {
        // Capture the timer locally so we don't access an isolated property
        // from the nonisolated deinit. Invalidate it from the main run loop.
        let t = timer
        DispatchQueue.main.async { t?.invalidate() }
    }

    private var lastStatsTick: Int = -1

    func refresh() {
        let svc = StatsService.shared
        // Skip the republish when nothing changed since the last tick, so an
        // idle second does not re-render the whole stats view.
        guard svc.statsTick != lastStatsTick else { return }
        lastStatsTick = svc.statsTick
        stats = svc.stats
        topPresets = svc.topPresets
        topInputs = svc.topInputs
        topControllers = svc.topControllers
        daysTracked = svc.daysTracked
        last14DaysConnected = svc.last14DaysConnected
    }
}

/// The Statistics sheet's "This session" row: uptime, energy, CPU and
/// battery, live once a second. Its own view so SystemStatsService's 1 Hz
/// publish re-runs only this row; StatsView keeps the service sampling.
private struct PowerSessionCard: View {
    @ObservedObject private var sysStats = SystemStatsService.shared

    var body: some View {
        let c = sysStats.cumulative
        let p = sysStats.power
        return HStack(alignment: .top, spacing: 10) {
            powerTile(label: "Uptime", value: DurationText.short(c.sessionUptime), icon: "clock",
                      tint: .secondary, hint: String(localized: "Time since InputConfig began measuring, or since Reset."))
            powerTile(label: "Energy", value: formatEnergy(c.estimatedEnergyJoules), icon: "bolt.fill",
                      tint: .yellow, hint: String(localized: "Coarse estimate: CPU percent times time times a 5 W package."))
            powerTile(label: "Avg CPU", value: DeadzoneCalibrationView.percent(c.averageCpuPercent / 100, decimals: 1), icon: "cpu",
                      tint: cpuTint(for: c.averageCpuPercent), hint: String(localized: "Running mean since session start."))
            powerTile(label: "Peak CPU", value: DeadzoneCalibrationView.percent(c.peakCpuPercent / 100, decimals: 1), icon: "speedometer",
                      tint: cpuTint(for: c.peakCpuPercent), hint: String(localized: "Highest single sample this session."))
            if let pct = p.batteryPercent {
                powerTile(label: "Battery", value: DeadzoneCalibrationView.percent(Double(pct) / 100), icon: batteryIcon(for: pct),
                          tint: batteryTint(for: pct),
                          hint: [p.source.map(PowerText.source), p.batteryState.map(PowerText.state)].compactMap { $0 }.joined(separator: ", "))
            } else if let source = p.source {
                powerTile(label: "Power", value: PowerText.source(source), icon: "powerplug.fill",
                          tint: .green, hint: String(localized: "Where this Mac is drawing power from."))
            }
            if abs(p.batteryDeltaPercent) >= 0.5 {
                let delta = -p.batteryDeltaPercent
                powerTile(label: "This session", value: (delta / 100).formatted(.percent.sign(strategy: .always()).precision(.fractionLength(0))),
                          icon: delta < 0 ? "arrow.down.circle" : "arrow.up.circle",
                          tint: delta < 0 ? .orange : .green,
                          hint: String(localized: "Battery change since InputConfig began measuring, or since Reset."))
            }
        }
    }

    private func powerTile(label: LocalizedStringKey, value: String, icon: String,
                           tint: Color, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                StatIconBadge(icon: icon, tint: tint, diameter: 18)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(value)
                .font(.title3.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .innerWell()
        .help(hint)
        .accessibilityElement(children: .combine)
        .accessibilityHint(hint)
    }

    private func formatEnergy(_ joules: Double) -> String {
        // The unit in the app's language ("Дж" in Russian).
        let m = Measurement(value: joules, unit: UnitEnergy.joules)
        return joules < 1000
            ? m.formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
            : m.converted(to: .kilojoules).formatted(.measurement(width: .abbreviated, usage: .asProvided,
                                                                  numberFormatStyle: .number.precision(.fractionLength(1))))
    }

    private func cpuTint(for v: Double) -> Color {
        if v > 80 { return .red }
        if v > 40 { return .orange }
        return .green
    }

    private func batteryTint(for pct: Int) -> Color {
        if pct <= 15 { return .red }
        if pct <= 35 { return .orange }
        return .green
    }

    private func batteryIcon(for pct: Int) -> String {
        if pct >= 90 { return "battery.100" }
        if pct >= 65 { return "battery.75" }
        if pct >= 40 { return "battery.50" }
        if pct >= 15 { return "battery.25" }
        return "battery.0"
    }
}

/// A tinted icon on a soft disc of its own color: the one icon treatment
/// for Statistics (tiles, leaderboards, controllers, power, popovers), so
/// every icon reads as the same layered, translucent mark at any size.
/// Grows with Text Size alongside the glyph it holds.
struct StatIconBadge: View {
    let icon: String
    let tint: Color
    var diameter: CGFloat = 28
    @Environment(\.appTextScale) private var textScale

    var body: some View {
        let d = (diameter * textScale).rounded()
        // The glyph's font goes through the app's scaled .font, so it takes
        // the unscaled size; the controller glyph is sized directly.
        IconView(name: icon, glyphHeight: (d * 0.42).rounded())
            .font(.system(size: (diameter * 0.46).rounded(), weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .iconTint(tint)
            .frame(width: d, height: d)
            .background(Circle().fill(tint.opacity(0.16)))
            .accessibilityHidden(true)
    }
}

/// One tile: a tinted icon badge, the number, its name, and a detail line.
/// Glass like the rest of the page; hover lifts it with the tile's color and
/// a click opens the detail popover anchored to the tile.
/// Equal columns with every tile at the tallest tile's height, so a tile with
/// no subline or a two-line label never comes out a different size.
private struct EvenTileGrid: Layout {
    let columns: Int
    let spacing: CGFloat

    private func tileWidth(_ width: CGFloat) -> CGFloat {
        (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
    }

    private func tileHeight(_ subviews: Subviews, width: CGFloat) -> CGFloat {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }.max() ?? 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let rows = (subviews.count + columns - 1) / columns
        let height = tileHeight(subviews, width: tileWidth(width))
        return CGSize(width: width, height: CGFloat(rows) * height + CGFloat(max(0, rows - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = tileWidth(bounds.width)
        let height = tileHeight(subviews, width: width)
        for (index, tile) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % columns) * (width + spacing)
            let y = bounds.minY + CGFloat(index / columns) * (height + spacing)
            tile.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
        }
    }
}

struct StatTileView: View {
    let detail: StatDetail
    var subline: String = ""
    @State private var hovering: Bool = false
    @State private var showingDetail: Bool = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.appReduceMotion) private var appReduceMotion
    /// The system setting or the app's own Reduce motion switch.
    private var reduceMotion: Bool { systemReduceMotion || appReduceMotion }

    var body: some View {
        // Stays lit while its popover is open, so it is clear which tile
        // the popover belongs to.
        let lit = hovering || showingDetail
        Button {
            showingDetail.toggle()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    StatIconBadge(icon: detail.icon, tint: detail.tint, diameter: 28)
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.hint)
                        .opacity(lit ? 1 : 0)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(detail.value)
                        .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        // A count that moves (at most once a second) rolls
                        // its digits instead of jumping.
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: detail.value)
                    // Two lines: long translations ("Aggiornamenti della
                    // posizione del dito sul touchpad") keep the words that
                    // tell the counters apart.
                    Text(detail.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !subline.isEmpty {
                        Text(subline)
                            .font(.caption2)
                            .foregroundStyle(.hint)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                         tint: lit ? detail.tint.opacity(0.22) : nil)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(detail.tint.opacity(lit ? 0.45 : 0), lineWidth: 1)
            )
            .scaleEffect(reduceMotion ? 1.0 : (hovering ? 1.015 : 1.0))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: lit)
        }
        .buttonStyle(.plain)
        // macOS otherwise draws an accent focus ring around the first
        // focusable button when the sheet opens (the top-left tile gets
        // it). Hidden unless Keyboard navigation is on, so every tile
        // looks the same for pointer users and keyboard users still see
        // where focus is.
        .focusRingForKeyboardUsers()
        .onHover { hovering = $0 }
        .help("Details for \(detail.label)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(detail.label): \(detail.value)")
        .accessibilityValue(subline)
        // Voice Control answers to the label alone, not the changing number.
        .accessibilityInputLabels([Text(detail.label)])
        .accessibilityHint("Opens details")
        .accessibilityAddTraits(.isButton)
        // Last, so the tile's accessibility grouping above never reaches
        // into the popover's own elements.
        .popover(isPresented: $showingDetail, arrowEdge: .bottom) {
            StatDetailPopover(detail: detail)
        }
    }
}

/// The popover a tile opens: the metric, what it counts, related numbers,
/// and (when the data allows it) top-N leaderboards and a 14-day history.
/// Every section shares one shape, a small caption title over a quiet well,
/// and the popover sizes to its content on the system's translucent popover
/// surface.
struct StatDetailPopover: View {
    let detail: StatDetail
    @Environment(\.appTextScale) private var textScale

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Text(detail.explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !detail.related.isEmpty {
                section("By the numbers") {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(detail.related.enumerated()), id: \.offset) { _, pair in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(pair.label)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 8)
                                Text(pair.value)
                                    .font(.callout.monospacedDigit())
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(pair.label)
                            .accessibilityValue(pair.value)
                        }
                    }
                }
            }

            if let inputs = detail.topInputs, !inputs.isEmpty {
                section("Top inputs") {
                    leaderboard(inputs.map { (label: prettyInputLabel($0.key),
                                              value: "\($0.count)\u{00D7}",
                                              weight: Double($0.count)) })
                }
            }

            if let presets = detail.topPresets, !presets.isEmpty {
                section("Top presets") {
                    leaderboard(presets.map { (label: ShippedText.t($0.name),
                                               value: "\($0.count)\u{00D7}",
                                               weight: Double($0.count)) })
                }
            }

            if let ctrls = detail.topControllers, !ctrls.isEmpty {
                section("Top controllers") {
                    leaderboard(ctrls.map { (label: $0.name,
                                             value: timeStr($0.seconds),
                                             weight: $0.seconds) })
                }
            }

            if let last14 = detail.last14Days, !last14.isEmpty {
                section("Last 14 days") {
                    sparkline(values: last14)
                }
            }
        }
        .padding(16)
        .frame(width: (320 * textScale).rounded(), alignment: .leading)
        .modifier(StatPopoverBackdrop())
    }

    /// Same badge and number styling as the tile it came from.
    private var header: some View {
        HStack(spacing: 10) {
            StatIconBadge(icon: detail.icon, tint: detail.tint, diameter: 34)
            VStack(alignment: .leading, spacing: 0) {
                Text(detail.value)
                    .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(detail.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.label)
        .accessibilityValue(detail.value)
        .accessibilityAddTraits(.isHeader)
    }

    /// One section: a caption title over its content in a quiet well.
    private func section<Content: View>(_ title: LocalizedStringKey,
                                        @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .innerWell()
        }
    }

    /// Leaderboard rows drawn like the dashboard's own: the name and its
    /// value on one line, a thin bar under them sized by share of the leader.
    private func leaderboard(_ rows: [(label: String, value: String, weight: Double)]) -> some View {
        let maxWeight = max(1, rows.map(\.weight).max() ?? 1)
        return VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(row.label)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help("\(row.label): \(row.value)")
                        Spacer(minLength: 4)
                        Text(row.value)
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(detail.tint.opacity(0.8))
                                .frame(width: max(3, CGFloat(row.weight / maxWeight) * geo.size.width))
                        }
                    }
                    .frame(height: 4)
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(row.label)
                .accessibilityValue(row.value)
            }
        }
    }

    /// Compact bar chart of the 14-day history, filling the well's width.
    private func sparkline(values: [Double]) -> some View {
        let maxValue = max(1, values.max() ?? 1)
        let total = values.reduce(0, +)
        let peak = values.max() ?? 0
        let activeDays = values.filter { $0 > 0 }.count
        let height: CGFloat = 44
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, v in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(v > 0 ? detail.tint.opacity(0.8) : Color.primary.opacity(0.08))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, CGFloat(v / maxValue) * height))
            }
        }
        .frame(height: height, alignment: .bottom)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Last 14 days")
        .accessibilityValue(activeDays == 1
                            ? String(localized: "\(timeStr(total)) total across 1 active day, busiest day \(timeStr(peak))")
                            : String(localized: "\(timeStr(total)) total across \(activeDays) active days, busiest day \(timeStr(peak))"))
    }

    private func timeStr(_ s: TimeInterval) -> String { DurationText.short(s) }

    private func prettyInputLabel(_ key: String) -> String { StatsView.inputLabel(key) }
}

/// The popover keeps the system's own translucent surface (Liquid Glass on
/// macOS 26 and later, the frosted popover material before that), which
/// already follows the system Reduce Transparency setting. The app's own
/// Reduce Transparency switch swaps in a solid window color, the same rule
/// every glass surface in the app follows.
private struct StatPopoverBackdrop: ViewModifier {
    @AppStorage("InputConfig.a11y.reduceTransparency") private var reduceTransparency = false

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.presentationBackground(Color(nsColor: .windowBackgroundColor))
        } else {
            content
        }
    }
}
