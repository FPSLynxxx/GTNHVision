import SwiftUI

/// Native Apple visionOS HIG Custom GUI Maker embedded inside the XROS Control Hub (`WMControlHubView`).
/// Lets users author custom spatial dashboards (widgets, telemetry/block bindings, accents, 1-col/2-col spans,
/// reordering, delete confirmations) and spawn them directly as unlimited spatial windows inside `WMStore`.
struct WMGuiMakerView: View {
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @EnvironmentObject private var wm: WMStore

    @State private var newGuiTitle: String = ""
    @State private var isRenamingGui: Bool = false
    @State private var renameGuiDraft: String = ""

    // New widget composer state
    @State private var draftKind: DashboardWidgetKind = .progressBar
    @State private var draftSourceMode: Int = 0 // 0 = System Metric, 1 = Bound Blocks (Single or Sum), 2 = Static Label
    @State private var draftMetric: SystemMetricKind = .serverTps
    @State private var draftBlockField: BlockFieldExtractor = .fluidLevel
    @State private var draftAggregateOp: AggregateOp = .sum
    @State private var draftDrawerSlot: Int = -1 // -1 = Auto/Primary, 0..3 = Specific Drawer Slot
    @State private var selectedRecentBlockIds: Set<String> = []
    @State private var draftLabel: String = ""
    @State private var draftAccent: DashboardAccent = .cyan
    @State private var draftColSpan: Int = 2
    // Wave 2 Threshold Alarm composer
    @State private var enableThreshold: Bool = false
    @State private var thresholdComp: ThresholdComparator = .below
    @State private var thresholdPercent: Double = 20.0
    @State private var thresholdSpawnBeacon: Bool = true

    // Confirmation targets
    @State private var pendingDeleteDashboard: CustomDashboardSpec? = nil
    @State private var pendingDeleteWidget: (dashId: String, widget: DashboardWidget)? = nil

    private static let cardRadius: CGFloat = 16

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                dashboardSelectorSection
                if let active = dashboardStore.activeDashboard {
                    Divider()
                    widgetComposerSection(for: active)
                    Divider()
                    widgetListSection(for: active)
                }
            }
            .padding(20)
        }
        .confirmationDialog(
            "Delete Custom GUI \"\(pendingDeleteDashboard?.title ?? "")\"?",
            isPresented: Binding(get: { pendingDeleteDashboard != nil }, set: { if !$0 { pendingDeleteDashboard = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete GUI", role: .destructive) {
                if let target = pendingDeleteDashboard {
                    dashboardStore.deleteDashboard(id: target.id)
                    wm.showToast("Deleted GUI \"\(target.title)\"", canUndo: false)
                }
                pendingDeleteDashboard = nil
            }
            Button("Cancel", role: .cancel) { pendingDeleteDashboard = nil }
        } message: {
            Text("This permanently deletes this custom GUI and its widget configuration.")
        }
        .confirmationDialog(
            "Delete Widget \"\(pendingDeleteWidget?.widget.label ?? "")\"?",
            isPresented: Binding(get: { pendingDeleteWidget != nil }, set: { if !$0 { pendingDeleteWidget = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Widget", role: .destructive) {
                if let target = pendingDeleteWidget {
                    dashboardStore.removeWidget(from: target.dashId, widgetId: target.widget.id)
                }
                pendingDeleteWidget = nil
            }
            Button("Cancel", role: .cancel) { pendingDeleteWidget = nil }
        }
    }

    // MARK: - 1. Custom GUI Selector, Create, Rename, Delete & Spawn

    private var dashboardSelectorSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Custom GUI Maker")
                .font(.headline.weight(.bold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField("New GUI name (e.g. EBF Wall)", text: $newGuiTitle)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.weight(.medium))

                Button {
                    let trimmed = newGuiTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    _ = dashboardStore.createBlankDashboard(title: trimmed.isEmpty ? "Custom GUI \(dashboardStore.dashboards.count + 1)" : trimmed)
                    newGuiTitle = ""
                } label: {
                    Label("New", systemImage: "plus")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)

                Button {
                    _ = dashboardStore.createPowerTemplate()
                } label: {
                    Label("Template", systemImage: "bolt.fill")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }

            // Saved GUIs list (strictly vertical, zero sidescrolling)
            ForEach(dashboardStore.dashboards) { dash in
                let isSelected = (dashboardStore.activeDashboard?.id == dash.id)
                HStack(spacing: 12) {
                    if isRenamingGui && isSelected {
                        TextField("GUI Title", text: $renameGuiDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                dashboardStore.renameDashboard(id: dash.id, title: renameGuiDraft)
                                isRenamingGui = false
                            }
                        WMHigIconButton(systemImage: "checkmark", label: "Save GUI Title", tint: Color.accentColor.opacity(0.22), foreground: Color.accentColor) {
                            dashboardStore.renameDashboard(id: dash.id, title: renameGuiDraft)
                            isRenamingGui = false
                        }
                    } else {
                        Button {
                            dashboardStore.activeDashboardId = dash.id
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dash.title)
                                    .font(.body.weight(.bold))
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                    .lineLimit(1)
                                Text("\(dash.widgets.count) widget\(dash.widgets.count == 1 ? "" : "s")\(isSelected ? " · Editing" : "")")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)

                        Button {
                            _ = wm.popOutDashboard(dash)
                        } label: {
                            Label("Spawn", systemImage: "arrow.up.right.square")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                        .contentShape(.hoverEffect, Capsule())
                        .hoverEffect(.highlight)
                        .help("Spawn \"\(dash.title)\" as a floating spatial window")

                        WMHigIconButton(systemImage: "pencil", label: "Rename \(dash.title)", tint: Color.secondary.opacity(0.14)) {
                            dashboardStore.activeDashboardId = dash.id
                            renameGuiDraft = dash.title
                            isRenamingGui = true
                        }

                        WMHigIconButton(systemImage: "trash", label: "Delete \(dash.title)", tint: Color.red.opacity(0.16), role: .destructive) {
                            pendingDeleteDashboard = dash
                        }
                    }
                }
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
                        .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1.5)
                )
            }
        }
    }

    // MARK: - 2. Add Widget Composer

    private func widgetComposerSection(for dash: CustomDashboardSpec) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Widget to \"\(dash.title)\"")
                .font(.headline.weight(.bold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                Picker("Widget Type", selection: $draftKind) {
                    ForEach(DashboardWidgetKind.allCases) { kind in
                        Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: draftKind) { _, next in
                    draftColSpan = next.defaultColSpan
                }

                Picker("Data Source", selection: $draftSourceMode) {
                    Text("System Metric").tag(0)
                    Text("Blocks / Totals").tag(1)
                    Text("Static Text").tag(2)
                }
                .pickerStyle(.segmented)

                if draftSourceMode == 0 {
                    Picker("Telemetry Metric", selection: $draftMetric) {
                        ForEach(SystemMetricKind.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .pickerStyle(.menu)
                } else if draftSourceMode == 1 {
                    // Wave 1 Mix-and-Match Recent Inspected Blocks Tray (check 1 for single, 2+ for Total/Sum or Chain!)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Recent Blocks Tray (check 1 block, or 2+ for Combined Total / Chain)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)

                        if dashboardStore.recentInspectedBlocks.isEmpty {
                            if let blk = sceneManager.inspectedBlock {
                                Text("Active Block: \(blk.name) (\(blk.x), \(blk.y), \(blk.z))")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Text("Pinch tanks, drawers, or batteries in your world to populate the Mix & Match tray.")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(dashboardStore.recentInspectedBlocks.prefix(8)) { entry in
                                let isPicked = selectedRecentBlockIds.contains(entry.id)
                                Button {
                                    if isPicked {
                                        selectedRecentBlockIds.remove(entry.id)
                                    } else {
                                        selectedRecentBlockIds.insert(entry.id)
                                        // Smart auto-field based on block category
                                        switch entry.category {
                                        case .fluid: draftBlockField = .fluidLevel
                                        case .item: draftBlockField = .storageCount
                                        case .power: draftBlockField = .energyCharge
                                        case .machine: draftBlockField = .machineProgress
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isPicked ? Color.accentColor : Color.secondary)
                                        Image(systemName: entry.category.systemImage)
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.name)
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("(\(entry.x), \(entry.y), \(entry.z))\(entry.drawerSlotNames.isEmpty ? "" : " · \(entry.drawerSlotNames.count) drawer slots")")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(8)
                                    .background(isPicked ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Picker("Field to Read", selection: $draftBlockField) {
                            ForEach(BlockFieldExtractor.allCases) { f in
                                Text(f.displayName).tag(f)
                            }
                        }
                        .pickerStyle(.menu)

                        if selectedRecentBlockIds.count >= 2 && draftKind != .productionChain {
                            Picker("Combine Mode", selection: $draftAggregateOp) {
                                ForEach(AggregateOp.allCases) { op in
                                    Text(op.displayName).tag(op)
                                }
                            }
                            .pickerStyle(.menu)
                        }

                        if draftBlockField == .storageCount {
                            Picker("Drawer Slot", selection: $draftDrawerSlot) {
                                Text("Auto / First Item").tag(-1)
                                Text("Slot 0 (Top-Left)").tag(0)
                                Text("Slot 1 (Top-Right)").tag(1)
                                Text("Slot 2 (Bottom-Left)").tag(2)
                                Text("Slot 3 (Bottom-Right)").tag(3)
                            }
                            .pickerStyle(.menu)
                        }
                    }
                }

                // Wave 2 Optional Threshold Alarm Rule
                Toggle("Enable Threshold Alarm", isOn: $enableThreshold)
                    .font(.callout.weight(.semibold))
                if enableThreshold {
                    HStack(spacing: 10) {
                        Picker("When", selection: $thresholdComp) {
                            Text("Below <").tag(ThresholdComparator.below)
                            Text("Above >").tag(ThresholdComparator.above)
                        }
                        .pickerStyle(.segmented)
                        Text("\(Int(thresholdPercent))%")
                            .font(.callout.monospacedDigit().weight(.bold))
                            .frame(minWidth: 44)
                    }
                    Slider(value: $thresholdPercent, in: 5...95, step: 5)
                    Toggle("Spawn 3D Alert Beacon in World", isOn: $thresholdSpawnBeacon)
                        .font(.caption.weight(.semibold))
                }

                TextField("Widget Label (optional)", text: $draftLabel)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.weight(.medium))

                HStack(spacing: 10) {
                    ForEach(DashboardAccent.allCases) { accent in
                        Button {
                            draftAccent = accent
                        } label: {
                            Circle()
                                .fill(accent.color)
                                .frame(width: 24, height: 24)
                                .overlay(Circle().strokeBorder(Color.primary, lineWidth: draftAccent == accent ? 2.5 : 0))
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, Circle())
                        .hoverEffect(.highlight)
                        .help("Accent: \(accent.rawValue.capitalized)")
                    }
                    Spacer(minLength: 4)
                    Button(draftColSpan == 2 ? "Full Width" : "Half Width") {
                        draftColSpan = (draftColSpan == 2) ? 1 : 2
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }

                Button {
                    let source: DashboardDataSource
                    let fallbackLabel: String
                    if draftSourceMode == 0 {
                        source = .systemMetric(draftMetric)
                        fallbackLabel = draftMetric.displayName
                    } else if draftSourceMode == 1 {
                        let pickedEntries = dashboardStore.recentInspectedBlocks.filter { selectedRecentBlockIds.contains($0.id) }
                        let slotVal: Int? = draftDrawerSlot >= 0 ? draftDrawerSlot : nil
                        let boundRefs: [BoundBlockRef] = {
                            if !pickedEntries.isEmpty {
                                return pickedEntries.map { BoundBlockRef(x: $0.x, y: $0.y, z: $0.z, blockName: $0.name, slot: slotVal) }
                            }
                            if let blk = sceneManager.inspectedBlock {
                                return [BoundBlockRef(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, slot: slotVal)]
                            }
                            return []
                        }()

                        if draftKind == .wailaThumbnail, let first = boundRefs.first {
                            source = .wailaSnapshot(x: first.x, y: first.y, z: first.z, blockName: first.blockName)
                            fallbackLabel = first.blockName
                        } else if draftKind == .productionChain && !boundRefs.isEmpty {
                            let stages = boundRefs.map { ref -> ChainStageBinding in
                                let entry = dashboardStore.recentInspectedBlocks.first { $0.id == ref.coordKey }
                                let f: BlockFieldExtractor = {
                                    switch entry?.category {
                                    case .fluid: return .fluidLevel
                                    case .item: return .storageCount
                                    case .power: return .energyCharge
                                    default: return draftBlockField
                                    }
                                }()
                                return ChainStageBinding(label: ref.blockName, blocks: [ref], field: f, accent: draftAccent)
                            }
                            source = .productionChain(stages: stages)
                            fallbackLabel = "Production Chain"
                        } else if boundRefs.count >= 2 || slotVal != nil {
                            source = .multiBlockAggregate(blocks: boundRefs, field: draftBlockField, op: draftAggregateOp)
                            fallbackLabel = boundRefs.count >= 2 ? "Total \(draftBlockField.displayName)" : (boundRefs.first?.blockName ?? "Drawer")
                        } else if let first = boundRefs.first {
                            source = .worldBlock(x: first.x, y: first.y, z: first.z, blockName: first.blockName, field: draftBlockField)
                            fallbackLabel = first.blockName
                        } else {
                            source = .staticText("Unassigned Block")
                            fallbackLabel = "Unassigned"
                        }
                    } else {
                        let txt = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        source = .staticText(txt.isEmpty ? "Factory Section" : txt)
                        fallbackLabel = txt.isEmpty ? "Factory Section" : txt
                    }
                    let finalLabel = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    let alarmRule: DashboardThresholdRule? = enableThreshold
                        ? DashboardThresholdRule(
                            comparator: thresholdComp,
                            thresholdPercent: thresholdPercent,
                            severity: thresholdPercent <= 15 ? .critical : .warn,
                            spawn3DBeacon: thresholdSpawnBeacon
                        )
                        : nil
                    let widget = DashboardWidget(
                        kind: draftKind,
                        label: finalLabel.isEmpty ? fallbackLabel : finalLabel,
                        accent: draftAccent,
                        colSpan: draftColSpan,
                        source: source,
                        threshold: alarmRule
                    )
                    dashboardStore.addWidget(to: dash.id, widget: widget)
                    draftLabel = ""
                    selectedRecentBlockIds.removeAll()
                } label: {
                    Label("Add Widget", systemImage: "plus.circle.fill")
                        .font(.callout.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
        }
    }

    // MARK: - 3. Widget Stack List (Reorder, Span Toggle, Confirmed Delete)

    private func widgetListSection(for dash: CustomDashboardSpec) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Widgets in \"\(dash.title)\" (\(dash.widgets.count))")
                .font(.headline.weight(.bold))
                .foregroundStyle(.secondary)

            if dash.widgets.isEmpty {
                Text("No widgets yet. Add a live graph, fill bar, or metric card above.")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(dash.widgets.enumerated()), id: \.element.id) { idx, w in
                    HStack(spacing: 12) {
                        Image(systemName: w.kind.systemImage)
                            .font(.body.weight(.bold))
                            .foregroundStyle(w.accent.color)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(w.label)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(w.kind.displayName) · \(w.colSpan == 2 ? "Full" : "Half") · \(w.source.summaryLabel)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        WMHigIconButton(systemImage: "arrow.up", label: "Move Up", tint: Color.secondary.opacity(0.14), isDisabled: idx == 0) {
                            dashboardStore.moveWidget(in: dash.id, widgetId: w.id, delta: -1)
                        }

                        WMHigIconButton(systemImage: "arrow.down", label: "Move Down", tint: Color.secondary.opacity(0.14), isDisabled: idx == dash.widgets.count - 1) {
                            dashboardStore.moveWidget(in: dash.id, widgetId: w.id, delta: 1)
                        }

                        WMHigIconButton(systemImage: w.colSpan == 2 ? "rectangle.split.2x1" : "rectangle", label: "Toggle Width", tint: Color.secondary.opacity(0.14)) {
                            dashboardStore.toggleWidgetColSpan(in: dash.id, widgetId: w.id)
                        }

                        WMHigIconButton(systemImage: "trash", label: "Delete \(w.label)", tint: Color.red.opacity(0.16), role: .destructive) {
                            pendingDeleteWidget = (dash.id, w)
                        }
                    }
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
                }
            }
        }
    }
}
