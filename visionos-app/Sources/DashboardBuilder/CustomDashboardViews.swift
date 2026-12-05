import SwiftUI

/// Apple visionOS HIG Custom Spatial GUI Builder & Live Multi-System Dashboard Canvas.
///
/// Design principles:
/// - **Serene View Mode vs. Focused Edit Mode:** Zero clutter during normal factory monitoring;
///   1-tap `Edit` reveals 44pt gaze-pinch reorder, span toggle (`1×`/`2×`), inspector, and widget palette.
/// - **2-Column Adaptive Grid:** Eliminates finicky pixel-dragging in VR — every widget snaps cleanly
///   to either half-width (`1 Col`) or full-width (`2 Col`) inside translucent Liquid Glass cards.
/// - **Multi-Block + Multi-System Binding:** Mix LSC graphs, server TPS, GregTech fault badges,
///   and live metrics from arbitrary world blocks `(x, y, z)` on a single custom GUI!
struct CustomDashboardCanvasView: View {
    @EnvironmentObject private var bridge: BridgeClient
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var wm: WMStore
    @ObservedObject var store: CustomDashboardStore
    /// When non-nil, this view is running inside a dedicated Popped-Out Custom GUI window locked to this dashboard ID.
    var lockedDashboardId: String? = nil

    @State private var isEditing: Bool = false
    @State private var editingWidget: DashboardWidget? = nil
    @State private var isAddingDashboard: Bool = false

    private var isPoppedOut: Bool {
        lockedDashboardId != nil
    }

    private var dashboard: CustomDashboardSpec? {
        if let lockedId = lockedDashboardId {
            return store.dashboards.first { $0.id == lockedId }
        }
        return store.activeDashboard
    }

    var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider().overlay(Color.white.opacity(0.14))

            if let dash = dashboard {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        widgetRows(for: dash)
                        if isEditing {
                            addWidgetPalette(for: dash)
                        }
                    }
                    .padding(14)
                }
            } else {
                emptyState
            }
        }
        .sheet(item: $editingWidget) { widget in
            if let dash = dashboard {
                WidgetInspectorSheet(
                    widget: widget,
                    inspectedBlock: sceneManager.inspectedBlock,
                    onSave: { updated in
                        store.updateWidget(in: dash.id, widget: updated)
                        editingWidget = nil
                    },
                    onCancel: {
                        editingWidget = nil
                    }
                )
            }
        }
    }

    // MARK: - Top Dashboard Switcher + Edit Toggle (Apple HIG 44pt Targets)

    private var topToolbar: some View {
        HStack(spacing: 8) {
            if isPoppedOut {
                if let dash = dashboard {
                    HStack(spacing: 7) {
                        Image(systemName: dash.icon)
                            .font(.callout.bold())
                            .foregroundStyle(Color.cyan)
                        Text("\(dash.widgets.count) widget\(dash.widgets.count == 1 ? "" : "s")")
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.leading, 4)
                }
                Spacer(minLength: 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.dashboards) { d in
                            let selected = d.id == dashboard?.id
                            Button {
                                store.activeDashboardId = d.id
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: d.icon)
                                        .font(.caption.bold())
                                    Text(d.title)
                                        .font(.caption.bold())
                                        .lineLimit(1)
                                }
                                .foregroundStyle(selected ? Color.black : Color.white)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 40)
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .tint(selected ? Color.cyan : Color.white.opacity(0.12))
                            .hoverEffect(.highlight)
                        }

                        Menu {
                            Button {
                                _ = store.createPowerTemplate()
                                isEditing = false
                            } label: {
                                Label("New Power Grid GUI", systemImage: "bolt.batteryblock.fill")
                            }
                            Button {
                                _ = store.createBlankDashboard(title: "Custom GUI \(store.dashboards.count + 1)")
                                isEditing = true
                            } label: {
                                Label("New Blank GUI", systemImage: "plus.rectangle.on.rectangle")
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.callout.bold())
                                .foregroundStyle(Color.cyan)
                                .frame(width: 40, height: 40)
                                .background(Color.cyan.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .help("Create a new custom GUI")
                    }
                }

                if let dash = dashboard {
                    let alreadyPopped = wm.windows.contains { $0.payload.dashboardId == dash.id && $0.isOpen }
                    Button {
                        _ = wm.popOutDashboard(dash)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: alreadyPopped ? "rectangle.portrait.on.rectangle.portrait.fill" : "arrow.up.right.square")
                                .font(.caption.bold())
                            Text(alreadyPopped ? "Focus" : "Pop Out")
                                .font(.caption.bold())
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(alreadyPopped ? Color.indigo : Color.cyan.opacity(0.32))
                    .hoverEffect(.highlight)
                    .help("Pop this custom GUI out into its own independent Spatial Window")
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isEditing.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isEditing ? "checkmark" : "slider.horizontal.3")
                    Text(isEditing ? "Done" : "Edit")
                        .font(.caption.bold())
                }
                .foregroundStyle(isEditing ? Color.black : Color.white)
                .padding(.horizontal, 13)
                .frame(minHeight: 40)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(isEditing ? Color.green : Color.white.opacity(0.16))
            .hoverEffect(.highlight)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Responsive 2-Column Widget Grid

    @ViewBuilder
    private func widgetRows(for dash: CustomDashboardSpec) -> some View {
        let rows = packRows(dash.widgets)
        ForEach(rows.indices, id: \.self) { rIdx in
            let row = rows[rIdx]
            HStack(alignment: .top, spacing: 10) {
                ForEach(row) { widget in
                    widgetCard(widget: widget, dashboardId: dash.id)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func packRows(_ widgets: [DashboardWidget]) -> [[DashboardWidget]] {
        var rows: [[DashboardWidget]] = []
        var pendingHalf: DashboardWidget? = nil
        for w in widgets {
            if w.colSpan >= 2 {
                if let half = pendingHalf {
                    rows.append([half])
                    pendingHalf = nil
                }
                rows.append([w])
            } else {
                if let half = pendingHalf {
                    rows.append([half, w])
                    pendingHalf = nil
                } else {
                    pendingHalf = w
                }
            }
        }
        if let half = pendingHalf {
            rows.append([half])
        }
        return rows
    }

    private func widgetCard(widget: DashboardWidget, dashboardId: String) -> some View {
        let reading = store.resolveReading(for: widget, bridge: bridge, sceneManager: sceneManager)

        return VStack(alignment: .leading, spacing: 8) {
            if widget.kind == .sectionLabel {
                HStack(spacing: 8) {
                    Text(widget.label.uppercased())
                        .font(.caption.bold())
                        .foregroundStyle(widget.accent.color)
                        .tracking(0.8)
                    Rectangle()
                        .fill(widget.accent.color.opacity(0.28))
                        .frame(height: 1)
                }
                if !reading.primaryText.isEmpty && reading.primaryText != widget.label {
                    Text(reading.primaryText)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: widget.kind.systemImage)
                        .font(.caption.bold())
                        .foregroundStyle(reading.accentColor)
                    Text(widget.label)
                        .font(.caption.bold())
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !isEditing, let coords = reading.boundCoords {
                        Button {
                            sceneManager.teleportTo(x: coords.x, y: coords.y, z: coords.z)
                        } label: {
                            Image(systemName: "location.fill")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.cyan)
                                .frame(width: 30, height: 30)
                                .background(Color.cyan.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .help("Teleport to bound block")
                    }
                }

                switch widget.kind {
                case .graph:
                    HStack(alignment: .firstTextBaseline) {
                        Text(reading.primaryText)
                            .font(.title3.monospacedDigit().bold())
                            .foregroundStyle(reading.accentColor)
                        Spacer()
                        Text(reading.secondaryText)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    SparklineCanvasView(values: reading.history, accent: reading.accentColor)
                        .frame(height: 62)

                case .progressBar:
                    let ratio = reading.progressRatio ?? 0.0
                    HStack {
                        Text(reading.secondaryText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                        Spacer()
                        Text(reading.primaryText)
                            .font(.subheadline.monospacedDigit().bold())
                            .foregroundStyle(reading.accentColor)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.14))
                            Capsule()
                                .fill(reading.accentColor)
                                .frame(width: max(8, geo.size.width * CGFloat(ratio)))
                        }
                    }
                    .frame(height: 11)

                case .metricText:
                    Text(reading.primaryText)
                        .font(.title3.monospacedDigit().bold())
                        .foregroundStyle(reading.accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if !reading.secondaryText.isEmpty {
                        Text(reading.secondaryText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }

                case .statusBadge:
                    HStack(spacing: 6) {
                        Circle()
                            .fill(reading.accentColor)
                            .frame(width: 9, height: 9)
                        Text(reading.primaryText)
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    }
                    if !reading.secondaryText.isEmpty {
                        Text(reading.secondaryText)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }

                case .sectionLabel:
                    EmptyView()

                case .productionChain:
                    if let stages = reading.chainStages, !stages.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(stages) { stage in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(stage.color)
                                        .frame(width: 8, height: 8)
                                    Text(stage.label)
                                        .font(.caption.bold())
                                        .foregroundStyle(Color.white)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(stage.valueText)
                                        .font(.caption.monospacedDigit().bold())
                                        .foregroundStyle(stage.color)
                                    if let coord = stage.primaryCoord, !isEditing {
                                        Button {
                                            sceneManager.teleportTo(x: coord.x, y: coord.y, z: coord.z)
                                        } label: {
                                            Image(systemName: "location.fill")
                                                .font(.caption2)
                                                .foregroundStyle(Color.cyan)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                if let ratio = stage.fillRatio {
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.white.opacity(0.12))
                                            Capsule().fill(stage.color).frame(width: max(6, geo.size.width * CGFloat(ratio)))
                                        }
                                    }
                                    .frame(height: 6)
                                }
                            }
                        }
                    } else {
                        Text(reading.primaryText)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }

                case .runway:
                    Text(reading.runwayText ?? reading.primaryText)
                        .font(.title3.monospacedDigit().bold())
                        .foregroundStyle(reading.accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if let rate = reading.rateText {
                        Text("\(rate) · \(reading.secondaryText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }

                case .wailaThumbnail:
                    if let coords = reading.boundCoords {
                        WMCachedImageView(
                            cacheKey: "dash_waila_\(coords.x),\(coords.y),\(coords.z)",
                            fallbackBase64: reading.wailaImageBase64
                        )
                        .frame(maxHeight: 112)
                    }
                    HStack {
                        Text(reading.primaryText)
                            .font(.caption.bold())
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                        Spacer()
                        Text(reading.secondaryText)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                }

                // Optional live Delta / Runway / Threshold Alarm footer
                if widget.kind != .runway && (reading.rateText != nil || reading.runwayText != nil || reading.alarmSeverity != nil) {
                    HStack(spacing: 8) {
                        if let rate = reading.rateText {
                            Text(rate)
                                .font(.caption2.monospacedDigit().bold())
                                .foregroundStyle(Color.secondary)
                        }
                        if let run = reading.runwayText {
                            Text("· \(run)")
                                .font(.caption2.monospacedDigit().bold())
                                .foregroundStyle(reading.alarmSeverity != nil ? reading.accentColor : Color.cyan)
                        }
                        Spacer(minLength: 0)
                        if let sev = reading.alarmSeverity {
                            Text(sev == .critical ? "CRITICAL" : "LOW")
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(sev == .critical ? Color.red : Color.orange, in: Capsule())
                        }
                    }
                }
            }

            if isEditing {
                Divider().overlay(Color.white.opacity(0.12))
                HStack(spacing: 6) {
                    editIconBtn("arrow.up") { store.moveWidget(in: dashboardId, widgetId: widget.id, delta: -1) }
                    editIconBtn("arrow.down") { store.moveWidget(in: dashboardId, widgetId: widget.id, delta: 1) }
                    editIconBtn(widget.colSpan == 2 ? "rectangle.split.2x1" : "rectangle") {
                        store.toggleWidgetColSpan(in: dashboardId, widgetId: widget.id)
                    }
                    Spacer()
                    Button {
                        editingWidget = widget
                    } label: {
                        Text("Configure")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(Color.blue)
                    .hoverEffect(.highlight)

                    editIconBtn("trash", tint: Color.red) {
                        store.removeWidget(from: dashboardId, widgetId: widget.id)
                    }
                }
            }
        }
        .padding(widget.kind == .sectionLabel ? 6 : 12)
        .background(
            widget.kind == .sectionLabel ? Color.clear : Color.white.opacity(0.065),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isEditing ? Color.cyan.opacity(0.45) : (widget.kind == .sectionLabel ? Color.clear : Color.white.opacity(0.10)),
                    lineWidth: isEditing ? 1.4 : 1.0
                )
        )
    }

    private func editIconBtn(_ icon: String, tint: Color = Color.white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.caption.bold())
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }

    // MARK: - Edit Mode Widget Palette (Apple HIG 44pt Capsules)

    private func addWidgetPalette(for dash: CustomDashboardSpec) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ADD WIDGET")
                .font(.caption2.bold())
                .foregroundStyle(Color.secondary)
                .tracking(0.8)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 8)], spacing: 8) {
                ForEach(DashboardWidgetKind.allCases) { kind in
                    Button {
                        let defaultSource: DashboardDataSource
                        if let blk = sceneManager.inspectedBlock, kind != .sectionLabel {
                            let extractor: BlockFieldExtractor = (kind == .progressBar) ? .fluidLevel : (kind == .statusBadge ? .machineStatus : .energyRate)
                            defaultSource = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: extractor)
                        } else if kind == .sectionLabel {
                            defaultSource = .staticText("Custom Section")
                        } else {
                            defaultSource = .systemMetric(kind == .statusBadge ? .alertCount : .serverTps)
                        }
                        let newWidget = DashboardWidget(
                            kind: kind,
                            label: kind == .sectionLabel ? "NEW SECTION" : kind.displayName,
                            accent: .cyan,
                            source: defaultSource
                        )
                        store.addWidget(to: dash.id, widget: newWidget)
                        editingWidget = newWidget
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: kind.systemImage)
                                .font(.caption.bold())
                            Text(kind.displayName)
                                .font(.caption.bold())
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(Color.cyan)
                    .hoverEffect(.highlight)
                }
            }
        }
        .padding(12)
        .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.3.group.fill")
                .font(.largeTitle)
                .foregroundStyle(Color.cyan)
            Text("Build a Custom Spatial Dashboard")
                .font(.headline)
                .foregroundStyle(Color.white)
            Button("Create Power Grid GUI") {
                _ = store.createPowerTemplate()
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(Color.cyan)
            .hoverEffect(.highlight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// High-contrast 90 fps SwiftUI `Canvas` sparkline graph for Live EU/t, Fill Level, and TPS trends.
private struct SparklineCanvasView: View {
    let values: [Double]
    let accent: Color

    var body: some View {
        Canvas { ctx, size in
            guard size.width > 4, size.height > 4 else { return }
            let pts = values.count >= 2 ? values : [0.0, 0.0]
            let minV = pts.min() ?? 0.0
            let maxV = pts.max() ?? 1.0
            let span = max(maxV - minV, 1e-4)

            var line = Path()
            var fill = Path()
            for (i, v) in pts.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(max(1, pts.count - 1))
                let norm = CGFloat((v - minV) / span)
                let y = size.height - (6 + norm * (size.height - 12))
                if i == 0 {
                    line.move(to: CGPoint(x: x, y: y))
                    fill.move(to: CGPoint(x: x, y: size.height))
                    fill.addLine(to: CGPoint(x: x, y: y))
                } else {
                    line.addLine(to: CGPoint(x: x, y: y))
                    fill.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.closeSubpath()

            ctx.fill(
                fill,
                with: .linearGradient(
                    Gradient(colors: [accent.opacity(0.32), accent.opacity(0.02)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
            ctx.stroke(line, with: .color(accent), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// Apple visionOS HIG Widget Configuration Sheet: bind to system telemetry OR the currently inspected block,
/// customize label, widget type, column width, and semantic accent color.
private struct WidgetInspectorSheet: View {
    @State private var draft: DashboardWidget
    let inspectedBlock: InspectResult?
    let onSave: (DashboardWidget) -> Void
    let onCancel: () -> Void

    init(
        widget: DashboardWidget,
        inspectedBlock: InspectResult?,
        onSave: @escaping (DashboardWidget) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: widget)
        self.inspectedBlock = inspectedBlock
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    TextField("Custom Label", text: $draft.label)
                    Picker("Widget Style", selection: $draft.kind) {
                        ForEach(DashboardWidgetKind.allCases) { k in
                            Label(k.displayName, systemImage: k.systemImage).tag(k)
                        }
                    }
                    Picker("Width", selection: $draft.colSpan) {
                        Text("Half Width (1 Col)").tag(1)
                        Text("Full Width (2 Cols)").tag(2)
                    }
                    .pickerStyle(.segmented)
                    HStack(spacing: 10) {
                        ForEach(DashboardAccent.allCases) { acc in
                            Button {
                                draft.accent = acc
                            } label: {
                                Circle()
                                    .fill(acc.color)
                                    .frame(width: 30, height: 30)
                                    .overlay(
                                        Circle().stroke(Color.white, lineWidth: draft.accent == acc ? 3 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Data Source") {
                    Text(draft.source.summaryLabel)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    if let blk = inspectedBlock {
                        Button {
                            let ext: BlockFieldExtractor = (draft.kind == .progressBar) ? .fluidLevel : (draft.kind == .statusBadge ? .machineStatus : .energyRate)
                            draft.source = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: ext)
                            if draft.label.isEmpty || draft.label == draft.kind.displayName {
                                draft.label = blk.name
                            }
                        } label: {
                            Label("Assign Inspected: \(blk.name) (\(blk.x), \(blk.y), \(blk.z))", systemImage: "cube.transparent")
                        }
                    }

                    if case .worldBlock(let bx, let by, let bz, let bName, let currentField) = draft.source {
                        Picker("Block Field", selection: Binding(
                            get: { currentField },
                            set: { newField in
                                draft.source = .worldBlock(x: bx, y: by, z: bz, blockName: bName, field: newField)
                            }
                        )) {
                            ForEach(BlockFieldExtractor.allCases) { ext in
                                Text(ext.displayName).tag(ext)
                            }
                        }
                    }

                    ForEach(SystemMetricKind.allCases) { metric in
                        Button {
                            draft.source = .systemMetric(metric)
                            if draft.label.isEmpty || draft.label == draft.kind.displayName {
                                draft.label = metric.displayName
                            }
                        } label: {
                            Label("System: \(metric.displayName)", systemImage: "waveform.path.ecg")
                        }
                    }
                }
            }
            .navigationTitle("Configure Widget")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(draft) }
                        .bold()
                }
            }
        }
        .frame(width: 480, height: 540)
    }
}
