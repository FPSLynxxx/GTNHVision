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
    @State private var isEditingNewWidget: Bool = false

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
        ZStack {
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

            if let widget = editingWidget, let dash = dashboard {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                    .onTapGesture {
                        editingWidget = nil
                        isEditingNewWidget = false
                    }

                WidgetInspectorSheet(
                    widget: widget,
                    inspectedBlock: sceneManager.inspectedBlock,
                    recentBlocks: store.recentInspectedBlocks,
                    currentDim: sceneManager.currentDimension,
                    onSave: { updated in
                        if isEditingNewWidget {
                            store.addWidget(to: dash.id, widget: updated)
                        } else {
                            store.updateWidget(in: dash.id, widget: updated)
                        }
                        editingWidget = nil
                        isEditingNewWidget = false
                    },
                    onCancel: {
                        editingWidget = nil
                        isEditingNewWidget = false
                    }
                )
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 1.2)
                )
                .padding(12)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.easeInOut(duration: 0.16), value: editingWidget?.id)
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
                            Section("Starter Blueprints") {
                                ForEach(DashboardBlueprintKind.allCases) { bp in
                                    Button {
                                        _ = store.createStarterBlueprint(bp, defaultDim: sceneManager.currentDimension)
                                        isEditing = false
                                    } label: {
                                        Label(bp.title, systemImage: bp.icon)
                                    }
                                }
                            }
                            Divider()
                            Button {
                                _ = store.createPowerTemplate()
                                isEditing = false
                            } label: {
                                Label("Minimal Power Skeleton", systemImage: "bolt.fill")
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
                                .frame(width: 44, height: 44)
                                .background(Color.cyan.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, Circle())
                        .hoverEffect(.highlight)
                        .help("Create a new custom GUI or Wave 3 Starter Blueprint")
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

            if dashboard != nil {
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Responsive 2-Column Widget Grid

    @ViewBuilder
    private func widgetRows(for dash: CustomDashboardSpec) -> some View {
        let rows = packRows(dash.widgets)
        let indexById: [UUID: Int] = Dictionary(uniqueKeysWithValues: dash.widgets.enumerated().map { ($0.element.id, $0.offset) })
        let totalCount = dash.widgets.count
        ForEach(rows.indices, id: \.self) { rIdx in
            let row = rows[rIdx]
            HStack(alignment: .top, spacing: 10) {
                ForEach(row) { widget in
                    let idx = indexById[widget.id] ?? 0
                    widgetCard(widget: widget, dashboardId: dash.id, widgetIndex: idx, totalWidgets: totalCount)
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

    private func widgetCard(widget: DashboardWidget, dashboardId: String, widgetIndex: Int, totalWidgets: Int) -> some View {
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
                                .frame(width: 36, height: 36)
                                .background(Color.cyan.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, Circle())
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
                                .frame(width: ratio <= 0.001 ? 0 : max(8, geo.size.width * CGFloat(ratio)))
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
                                                .font(.caption2.bold())
                                                .foregroundStyle(Color.cyan)
                                                .frame(width: 36, height: 36)
                                                .background(Color.cyan.opacity(0.16), in: Circle())
                                        }
                                        .buttonStyle(.plain)
                                        .contentShape(.hoverEffect, Circle())
                                        .hoverEffect(.highlight)
                                        .help("Teleport to \(stage.label)")
                                    }
                                }
                                if let ratio = stage.fillRatio {
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.white.opacity(0.12))
                                            Capsule().fill(stage.color).frame(width: ratio <= 0.001 ? 0 : max(6, geo.size.width * CGFloat(ratio)))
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
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(reading.runwayText ?? reading.primaryText)
                            .font(.title3.monospacedDigit().bold())
                            .foregroundStyle(reading.accentColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: 4)
                        if let sev = reading.alarmSeverity {
                            let badgeText: String = {
                                if sev == .critical { return "CRITICAL" }
                                return widget.threshold?.comparator == .above ? "HIGH" : "LOW"
                            }()
                            Text(badgeText)
                                .font(.caption2.bold())
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(sev == .critical ? Color.red : Color.orange, in: Capsule())
                        }
                    }
                    if let rate = reading.rateText {
                        Text(reading.secondaryText.isEmpty ? rate : "\(rate) · \(reading.secondaryText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    } else if !reading.secondaryText.isEmpty {
                        Text(reading.secondaryText)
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
                            let badgeText: String = {
                                if sev == .critical { return "CRITICAL" }
                                return widget.threshold?.comparator == .above ? "HIGH" : "LOW"
                            }()
                            Text(badgeText)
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
                HStack(spacing: 4) {
                    editIconBtn("arrow.up", isDisabled: widgetIndex <= 0) {
                        store.moveWidget(in: dashboardId, widgetId: widget.id, delta: -1)
                    }
                    editIconBtn("arrow.down", isDisabled: widgetIndex >= totalWidgets - 1) {
                        store.moveWidget(in: dashboardId, widgetId: widget.id, delta: 1)
                    }
                    editIconBtn(widget.colSpan == 2 ? "rectangle.split.2x1" : "rectangle") {
                        store.toggleWidgetColSpan(in: dashboardId, widgetId: widget.id)
                    }
                    Spacer(minLength: 2)
                    editIconBtn("slider.horizontal.3", tint: Color.cyan) {
                        isEditingNewWidget = false
                        editingWidget = widget
                    }
                    .help("Configure widget")

                    editIconBtn("trash", tint: Color.red) {
                        store.removeWidget(from: dashboardId, widgetId: widget.id)
                    }
                    .help("Delete widget")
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

    private func editIconBtn(_ icon: String, tint: Color = Color.white, isDisabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.caption.bold())
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, Circle())
        .hoverEffect(.highlight)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.35 : 1.0)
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
                        let defaultLabel: String
                        let blk = sceneManager.inspectedBlock
                        let curDim = sceneManager.currentDimension
                        switch kind {
                        case .sectionLabel:
                            defaultSource = .staticText("")
                            defaultLabel = "NEW SECTION"
                        case .wailaThumbnail:
                            if let blk {
                                defaultSource = .wailaSnapshot(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, dim: curDim)
                                defaultLabel = blk.name
                            } else if let first = store.recentInspectedBlocks.first {
                                defaultSource = .wailaSnapshot(x: first.x, y: first.y, z: first.z, blockName: first.name, dim: first.dim ?? curDim)
                                defaultLabel = first.name
                            } else {
                                defaultSource = .staticText("Pinch a block first")
                                defaultLabel = kind.displayName
                            }
                        case .productionChain:
                            let recent = Array(store.recentInspectedBlocks.prefix(3))
                            if !recent.isEmpty {
                                let stages = recent.map { entry -> ChainStageBinding in
                                    let f: BlockFieldExtractor = {
                                        switch entry.category {
                                        case .fluid: return .fluidLevel
                                        case .item: return .storageCount
                                        case .power: return .energyCharge
                                        case .machine: return .machineProgress
                                        }
                                    }()
                                    let ref = BoundBlockRef(x: entry.x, y: entry.y, z: entry.z, blockName: entry.name, slot: nil, dim: entry.dim ?? curDim)
                                    return ChainStageBinding(label: entry.name, blocks: [ref], field: f, accent: .cyan)
                                }
                                defaultSource = .productionChain(stages: stages)
                                defaultLabel = "Production Chain"
                            } else if let blk {
                                let ref = BoundBlockRef(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, slot: nil, dim: curDim)
                                defaultSource = .productionChain(stages: [ChainStageBinding(label: blk.name, blocks: [ref], field: .fluidLevel, accent: .cyan)])
                                defaultLabel = "Production Chain"
                            } else {
                                defaultSource = .productionChain(stages: [])
                                defaultLabel = "Production Chain"
                            }
                        case .runway:
                            if let blk {
                                defaultSource = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: .fluidLevel, dim: curDim)
                                defaultLabel = "\(blk.name) Runway"
                            } else if let first = store.recentInspectedBlocks.first {
                                let f: BlockFieldExtractor = first.category == .power ? .energyCharge : (first.category == .item ? .storageCount : .fluidLevel)
                                defaultSource = .worldBlock(x: first.x, y: first.y, z: first.z, blockName: first.name, field: f, dim: first.dim ?? curDim)
                                defaultLabel = "\(first.name) Runway"
                            } else {
                                defaultSource = .staticText("Pinch a tank or battery first")
                                defaultLabel = "Block Runway"
                            }
                        case .graph, .progressBar, .metricText, .statusBadge:
                            if let blk {
                                let extractor: BlockFieldExtractor = (kind == .progressBar) ? .fluidLevel : (kind == .statusBadge ? .machineStatus : .energyRate)
                                defaultSource = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: extractor, dim: curDim)
                                defaultLabel = blk.name
                            } else {
                                defaultSource = .systemMetric(kind == .statusBadge ? .alertCount : .serverTps)
                                defaultLabel = kind.displayName
                            }
                        }
                        let newWidget = DashboardWidget(
                            kind: kind,
                            label: defaultLabel,
                            accent: .cyan,
                            colSpan: kind.defaultColSpan,
                            source: defaultSource
                        )
                        isEditingNewWidget = true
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
            if let lockedId = lockedDashboardId {
                Image(systemName: "rectangle.slash")
                    .font(.largeTitle)
                    .foregroundStyle(Color.secondary)
                Text("This Custom GUI Was Deleted")
                    .font(.headline)
                    .foregroundStyle(Color.white)
                Button("Close Window") {
                    wm.closeDashboardWindowsAcrossModes(dashboardId: lockedId)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.red)
                .hoverEffect(.highlight)
            } else {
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

/// Inline Apple visionOS HIG Widget Configuration Panel (safe inside RealityKit Attachments — avoids orphaned `.sheet` presentations).
private struct WidgetInspectorSheet: View {
    @State private var draft: DashboardWidget
    @State private var enableThreshold: Bool
    @State private var thresholdComp: ThresholdComparator
    @State private var thresholdPercent: Double
    @State private var thresholdSeverity: ThresholdSeverity
    @State private var thresholdBeacon: Bool
    @State private var staticBodyText: String
    let inspectedBlock: InspectResult?
    let recentBlocks: [RecentBlockEntry]
    let currentDim: Int32
    let onSave: (DashboardWidget) -> Void
    let onCancel: () -> Void

    init(
        widget: DashboardWidget,
        inspectedBlock: InspectResult?,
        recentBlocks: [RecentBlockEntry] = [],
        currentDim: Int32 = 0,
        onSave: @escaping (DashboardWidget) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: widget)
        _enableThreshold = State(initialValue: widget.threshold != nil)
        _thresholdComp = State(initialValue: widget.threshold?.comparator ?? .below)
        _thresholdPercent = State(initialValue: widget.threshold?.thresholdPercent ?? 20.0)
        _thresholdSeverity = State(initialValue: widget.threshold?.severity ?? .warn)
        _thresholdBeacon = State(initialValue: widget.threshold?.spawn3DBeacon ?? true)
        if case .staticText(let txt) = widget.source {
            _staticBodyText = State(initialValue: txt)
        } else {
            _staticBodyText = State(initialValue: "")
        }
        self.inspectedBlock = inspectedBlock
        self.recentBlocks = recentBlocks
        self.currentDim = currentDim
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var isSourceValidForKind: Bool {
        switch draft.kind {
        case .sectionLabel:
            if case .staticText = draft.source { return true }
            return false
        case .wailaThumbnail:
            if case .wailaSnapshot = draft.source { return true }
            return false
        case .productionChain:
            if case .productionChain(let stages) = draft.source { return !stages.isEmpty }
            return false
        case .runway:
            return draft.source.supportsRunway
        case .graph, .progressBar, .metricText, .statusBadge:
            return true
        }
    }

    private func defaultField(for category: RecentBlockCategory, kind: DashboardWidgetKind) -> BlockFieldExtractor {
        if kind == .runway {
            switch category {
            case .fluid: return .fluidLevel
            case .item: return .storageCount
            case .power: return .energyCharge
            case .machine: return .fluidLevel
            }
        }
        switch category {
        case .fluid: return .fluidLevel
        case .item: return .storageCount
        case .power: return .energyCharge
        case .machine: return .machineProgress
        }
    }

    private func appendChainStage(x: Int, y: Int, z: Int, blockName: String, field: BlockFieldExtractor, dim: Int32?) {
        let ref = BoundBlockRef(x: x, y: y, z: z, blockName: blockName, slot: nil, dim: dim ?? currentDim)
        let newStage = ChainStageBinding(label: blockName, blocks: [ref], field: field, accent: draft.accent)
        if case .productionChain(var stages) = draft.source {
            stages.append(newStage)
            draft.source = .productionChain(stages: stages)
        } else {
            draft.source = .productionChain(stages: [newStage])
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                Spacer()
                Text("Configure Widget")
                    .font(.headline.bold())
                    .foregroundStyle(Color.white)
                Spacer()
                Button("Save") {
                    var finalDraft = draft
                    if case .staticText = finalDraft.source {
                        finalDraft.source = .staticText(staticBodyText)
                    }
                    let trimmedLabel = finalDraft.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedLabel.isEmpty {
                        finalDraft.label = finalDraft.source.summaryLabel
                    } else {
                        finalDraft.label = trimmedLabel
                    }
                    finalDraft.threshold = (enableThreshold && finalDraft.source.supportsThresholdPercent)
                        ? DashboardThresholdRule(
                            comparator: thresholdComp,
                            thresholdPercent: thresholdPercent,
                            severity: thresholdSeverity,
                            spawn3DBeacon: thresholdBeacon
                        )
                        : nil
                    onSave(finalDraft)
                }
                .bold()
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(Color.cyan)
                .disabled(!isSourceValidForKind)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(Color.white.opacity(0.14))

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("DISPLAY")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.secondary)
                        TextField("Custom Label", text: $draft.label)
                            .textFieldStyle(.roundedBorder)
                        Picker("Widget Style", selection: $draft.kind) {
                            ForEach(DashboardWidgetKind.allCases) { k in
                                Label(k.displayName, systemImage: k.systemImage).tag(k)
                            }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: draft.kind) { _, next in
                            switch next {
                            case .sectionLabel:
                                if case .staticText = draft.source { break }
                                draft.source = .staticText(staticBodyText)
                                enableThreshold = false
                            case .wailaThumbnail:
                                if case .wailaSnapshot = draft.source { break }
                                if let c = draft.source.allBoundCoordsWithDim.first {
                                    let bName: String = {
                                        switch draft.source {
                                        case .worldBlock(_, _, _, let name, _, _): return name
                                        case .multiBlockAggregate(let blocks, _, _): return blocks.first?.blockName ?? draft.label
                                        case .productionChain(let stages): return stages.first?.blocks.first?.blockName ?? draft.label
                                        default:
                                            return recentBlocks.first { $0.x == c.x && $0.y == c.y && $0.z == c.z }?.name ?? draft.label
                                        }
                                    }()
                                    draft.source = .wailaSnapshot(x: c.x, y: c.y, z: c.z, blockName: bName, dim: c.dim ?? currentDim)
                                } else if let blk = inspectedBlock {
                                    draft.source = .wailaSnapshot(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, dim: currentDim)
                                } else if let first = recentBlocks.first {
                                    draft.source = .wailaSnapshot(x: first.x, y: first.y, z: first.z, blockName: first.name, dim: first.dim ?? currentDim)
                                }
                                enableThreshold = false
                            case .productionChain:
                                if case .productionChain = draft.source { break }
                                switch draft.source {
                                case .multiBlockAggregate(let blocks, let field, _) where !blocks.isEmpty:
                                    let stages = blocks.map { ref in
                                        ChainStageBinding(label: ref.blockName, blocks: [ref], field: field, accent: draft.accent)
                                    }
                                    draft.source = .productionChain(stages: stages)
                                case .worldBlock(let x, let y, let z, let bName, let field, let dim):
                                    let ref = BoundBlockRef(x: x, y: y, z: z, blockName: bName, slot: nil, dim: dim ?? currentDim)
                                    draft.source = .productionChain(stages: [ChainStageBinding(label: bName, blocks: [ref], field: field, accent: draft.accent)])
                                case .wailaSnapshot(let x, let y, let z, let bName, let dim):
                                    let ref = BoundBlockRef(x: x, y: y, z: z, blockName: bName, slot: nil, dim: dim ?? currentDim)
                                    draft.source = .productionChain(stages: [ChainStageBinding(label: bName, blocks: [ref], field: .fluidLevel, accent: draft.accent)])
                                default:
                                    if let blk = inspectedBlock {
                                        let ref = BoundBlockRef(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, slot: nil, dim: currentDim)
                                        draft.source = .productionChain(stages: [ChainStageBinding(label: blk.name, blocks: [ref], field: .fluidLevel, accent: draft.accent)])
                                    } else {
                                        draft.source = .productionChain(stages: [])
                                    }
                                }
                                enableThreshold = false
                            case .runway:
                                switch draft.source {
                                case .worldBlock(let x, let y, let z, let bName, let field, let dim):
                                    if !field.supportsRunway {
                                        draft.source = .worldBlock(x: x, y: y, z: z, blockName: bName, field: .fluidLevel, dim: dim)
                                    }
                                case .multiBlockAggregate(let blocks, let field, let op):
                                    if !field.supportsRunway {
                                        draft.source = .multiBlockAggregate(blocks: blocks, field: .fluidLevel, op: op)
                                    }
                                case .wailaSnapshot(let x, let y, let z, let bName, let dim):
                                    draft.source = .worldBlock(x: x, y: y, z: z, blockName: bName, field: .fluidLevel, dim: dim)
                                case .productionChain(let stages):
                                    let refs = stages.flatMap(\.blocks)
                                    let f = stages.first?.field.supportsRunway == true ? stages.first!.field : .fluidLevel
                                    if refs.count >= 2 {
                                        draft.source = .multiBlockAggregate(blocks: refs, field: f, op: .sum)
                                    } else if let first = refs.first {
                                        draft.source = .worldBlock(x: first.x, y: first.y, z: first.z, blockName: first.blockName, field: f, dim: first.dim)
                                    }
                                default:
                                    if let blk = inspectedBlock {
                                        draft.source = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: .fluidLevel, dim: currentDim)
                                    } else if let first = recentBlocks.first {
                                        draft.source = .worldBlock(x: first.x, y: first.y, z: first.z, blockName: first.name, field: defaultField(for: first.category, kind: .runway), dim: first.dim ?? currentDim)
                                    }
                                }
                                if !draft.source.supportsThresholdPercent {
                                    enableThreshold = false
                                }
                            default:
                                switch draft.source {
                                case .wailaSnapshot(let x, let y, let z, let bName, let dim):
                                    let ext: BlockFieldExtractor = (next == .progressBar) ? .fluidLevel : (next == .statusBadge ? .machineStatus : .energyRate)
                                    draft.source = .worldBlock(x: x, y: y, z: z, blockName: bName, field: ext, dim: dim)
                                case .productionChain(let stages):
                                    let refs = stages.flatMap(\.blocks)
                                    let f = stages.first?.field ?? .fluidLevel
                                    if refs.count >= 2 {
                                        draft.source = .multiBlockAggregate(blocks: refs, field: f, op: .sum)
                                    } else if let first = refs.first {
                                        draft.source = .worldBlock(x: first.x, y: first.y, z: first.z, blockName: first.blockName, field: f, dim: first.dim)
                                    }
                                default:
                                    break
                                }
                                if !draft.source.supportsThresholdPercent {
                                    enableThreshold = false
                                }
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
                                        .frame(width: 28, height: 28)
                                        .overlay(
                                            Circle().stroke(Color.white, lineWidth: draft.accent == acc ? 3 : 0)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("DATA SOURCE")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.secondary)
                        Text(draft.source.summaryLabel)
                            .font(.caption)
                            .foregroundStyle(Color.cyan)

                        if draft.kind == .sectionLabel || {
                            if case .staticText = draft.source { return true }
                            return false
                        }() {
                            TextField("Subtitle / Body Text", text: $staticBodyText)
                                .textFieldStyle(.roundedBorder)
                        }

                        if draft.kind == .productionChain, case .productionChain(let stages) = draft.source, !stages.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(stages) { st in
                                    HStack(spacing: 6) {
                                        Text("\(st.label) · \(st.field.displayName)")
                                            .font(.caption2)
                                            .foregroundStyle(Color.white.opacity(0.85))
                                            .lineLimit(1)
                                        Spacer()
                                        Button {
                                            if case .productionChain(var cur) = draft.source {
                                                cur.removeAll { $0.id == st.id }
                                                draft.source = .productionChain(stages: cur)
                                            }
                                        } label: {
                                            Image(systemName: "minus.circle.fill")
                                                .font(.caption)
                                                .foregroundStyle(Color.red.opacity(0.85))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                        }

                        if draft.kind != .sectionLabel {
                            if let blk = inspectedBlock {
                                Button {
                                    if draft.kind == .wailaThumbnail {
                                        draft.source = .wailaSnapshot(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, dim: currentDim)
                                    } else if draft.kind == .productionChain {
                                        appendChainStage(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: .fluidLevel, dim: currentDim)
                                    } else {
                                        let ext: BlockFieldExtractor = (draft.kind == .progressBar || draft.kind == .runway) ? .fluidLevel : (draft.kind == .statusBadge ? .machineStatus : .energyRate)
                                        draft.source = .worldBlock(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, field: ext, dim: currentDim)
                                    }
                                    if draft.label.isEmpty || draft.label == draft.kind.displayName {
                                        draft.label = blk.name
                                    }
                                } label: {
                                    Label(
                                        draft.kind == .productionChain
                                            ? "Add Stage: \(blk.name) (\(blk.x), \(blk.y), \(blk.z))"
                                            : "Bind Inspected: \(blk.name) (\(blk.x), \(blk.y), \(blk.z))",
                                        systemImage: draft.kind == .productionChain ? "plus.circle" : "cube.transparent"
                                    )
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }

                            if !recentBlocks.isEmpty {
                                Menu {
                                    ForEach(recentBlocks.prefix(8)) { entry in
                                        Button("\(entry.name) (\(entry.x), \(entry.y), \(entry.z))") {
                                            if draft.kind == .wailaThumbnail {
                                                draft.source = .wailaSnapshot(x: entry.x, y: entry.y, z: entry.z, blockName: entry.name, dim: entry.dim ?? currentDim)
                                            } else if draft.kind == .productionChain {
                                                let ext = defaultField(for: entry.category, kind: .productionChain)
                                                appendChainStage(x: entry.x, y: entry.y, z: entry.z, blockName: entry.name, field: ext, dim: entry.dim ?? currentDim)
                                            } else {
                                                let ext = defaultField(for: entry.category, kind: draft.kind)
                                                draft.source = .worldBlock(x: entry.x, y: entry.y, z: entry.z, blockName: entry.name, field: ext, dim: entry.dim ?? currentDim)
                                            }
                                            if draft.label.isEmpty || draft.label == draft.kind.displayName {
                                                draft.label = entry.name
                                            }
                                        }
                                    }
                                } label: {
                                    Label(
                                        draft.kind == .productionChain ? "Add Recent Block Stage" : "Pick Recent Block",
                                        systemImage: "clock.arrow.circlepath"
                                    )
                                    .font(.caption.bold())
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }

                            let allowedFields: [BlockFieldExtractor] = draft.kind == .runway
                                ? BlockFieldExtractor.allCases.filter(\.supportsRunway)
                                : BlockFieldExtractor.allCases

                            if case .worldBlock(let bx, let by, let bz, let bName, let currentField, let bDim) = draft.source {
                                Picker("Block Field", selection: Binding(
                                    get: { currentField },
                                    set: { newField in
                                        draft.source = .worldBlock(x: bx, y: by, z: bz, blockName: bName, field: newField, dim: bDim)
                                        if !newField.supportsThresholdPercent { enableThreshold = false }
                                    }
                                )) {
                                    ForEach(allowedFields) { ext in
                                        Text(ext.displayName).tag(ext)
                                    }
                                }
                                .pickerStyle(.menu)
                            } else if case .multiBlockAggregate(let blocks, let currentField, let currentOp) = draft.source {
                                Picker("Block Field", selection: Binding(
                                    get: { currentField },
                                    set: { newField in
                                        draft.source = .multiBlockAggregate(blocks: blocks, field: newField, op: currentOp)
                                        if !newField.supportsThresholdPercent { enableThreshold = false }
                                    }
                                )) {
                                    ForEach(allowedFields) { ext in
                                        Text(ext.displayName).tag(ext)
                                    }
                                }
                                .pickerStyle(.menu)
                                Picker("Combine Mode", selection: Binding(
                                    get: { currentOp },
                                    set: { newOp in
                                        draft.source = .multiBlockAggregate(blocks: blocks, field: currentField, op: newOp)
                                    }
                                )) {
                                    ForEach(AggregateOp.allCases) { op in
                                        Text(op.displayName).tag(op)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }

                        if draft.kind != .sectionLabel && draft.kind != .wailaThumbnail && draft.kind != .productionChain && draft.kind != .runway {
                            HStack(spacing: 8) {
                                Menu {
                                    ForEach(SystemMetricKind.allCases) { metric in
                                        Button(metric.displayName) {
                                            draft.source = .systemMetric(metric)
                                            enableThreshold = false
                                            if draft.label.isEmpty || draft.label == draft.kind.displayName {
                                                draft.label = metric.displayName
                                            }
                                        }
                                    }
                                } label: {
                                    Label("System Metric", systemImage: "waveform.path.ecg")
                                        .font(.caption.bold())
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)

                                Button {
                                    draft.source = .staticText(staticBodyText)
                                    enableThreshold = false
                                } label: {
                                    Label("Static Text", systemImage: "text.alignleft")
                                        .font(.caption.bold())
                                }
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                            }
                        }

                        if !isSourceValidForKind {
                            Text("Pinch or pick a compatible block first for \(draft.kind.displayName).")
                                .font(.caption2)
                                .foregroundStyle(Color.orange)
                        }
                    }

                    if draft.source.supportsThresholdPercent {
                        Divider().overlay(Color.white.opacity(0.12))

                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("Threshold Alarm", isOn: $enableThreshold)
                                .font(.caption.bold())
                            if enableThreshold {
                                HStack(spacing: 8) {
                                    Picker("When", selection: $thresholdComp) {
                                        Text("Below <").tag(ThresholdComparator.below)
                                        Text("Above >").tag(ThresholdComparator.above)
                                    }
                                    .pickerStyle(.segmented)
                                    Text("\(Int(thresholdPercent))%")
                                        .font(.caption.monospacedDigit().bold())
                                        .frame(minWidth: 40)
                                }
                                Slider(value: $thresholdPercent, in: 5...95, step: 5)
                                Picker("Severity", selection: $thresholdSeverity) {
                                    Text("Warning").tag(ThresholdSeverity.warn)
                                    Text("Critical").tag(ThresholdSeverity.critical)
                                }
                                .pickerStyle(.segmented)
                                Toggle("Spawn 3D Alert Beacon", isOn: $thresholdBeacon)
                                    .font(.caption)
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
