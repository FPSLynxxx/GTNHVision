import SwiftUI

/// Native Apple visionOS HIG Custom GUI Maker embedded inside the XROS Control Hub (`WMControlHubView`).
/// Lets users author custom spatial dashboards (widgets, telemetry/block bindings, accents, 1-col/2-col spans,
/// reordering, delete confirmations) and spawn them directly as unlimited spatial windows inside `WMStore`.
struct WMGuiMakerView: View {
    @EnvironmentObject private var sceneManager: SceneManager
    @EnvironmentObject private var dashboardStore: CustomDashboardStore
    @EnvironmentObject private var wm: WMStore

    @State private var newGuiTitle: String = ""
    @State private var renamingDashboardId: String? = nil
    @State private var renameGuiDraft: String = ""

    // New / edit widget composer state
    @State private var editingWidgetId: UUID? = nil
    @State private var editingOriginalWidget: DashboardWidget? = nil
    @State private var draftKind: DashboardWidgetKind = .progressBar
    @State private var draftSourceMode: Int = 0 // 0 = System Metric, 1 = Bound Blocks (Single or Sum), 2 = Static Label
    @State private var draftMetric: SystemMetricKind = .serverTps
    @State private var draftBlockField: BlockFieldExtractor = .fluidLevel
    @State private var draftAggregateOp: AggregateOp = .sum
    @State private var draftDrawerSlot: Int = -1 // -1 = Auto/Primary, 0..3 = Specific Drawer Slot
    @State private var selectedRecentBlockIds: [String] = []
    @State private var draftLabel: String = ""
    @State private var draftStaticBody: String = ""
    @State private var draftAccent: DashboardAccent = .cyan
    @State private var draftColSpan: Int = 2
    // Wave 2 Threshold Alarm composer
    @State private var enableThreshold: Bool = false
    @State private var thresholdComp: ThresholdComparator = .below
    @State private var thresholdPercent: Double = 20.0
    @State private var thresholdSeverity: ThresholdSeverity = .warn
    @State private var thresholdSpawnBeacon: Bool = true

    // Inline delete confirmation state (avoids broken stacked `.confirmationDialog` on visionOS)
    @State private var confirmDeleteDashboardId: String? = nil
    @State private var originalSelectedBlockIds: [String] = []
    @FocusState private var isRenameGuiFieldFocused: Bool

    private static let cardRadius: CGFloat = 16

    /// True only when the current composer configuration produces a 0–100% numeric ratio that can trip a threshold alarm.
    private var canConfigureThreshold: Bool {
        draftSourceMode == 1
            && draftKind != .wailaThumbnail
            && draftKind != .productionChain
            && draftKind != .sectionLabel
            && draftBlockField.supportsThresholdPercent
    }

    /// Lookup map of all bound blocks from `editingOriginalWidget` so partial-tray edits preserve evicted blocks in order.
    private var originalBoundRefsByCoord: [String: BoundBlockRef] {
        guard let orig = editingOriginalWidget else { return [:] }
        var map: [String: BoundBlockRef] = [:]
        switch orig.source {
        case .worldBlock(let x, let y, let z, let bName, _, let dim):
            let ref = BoundBlockRef(x: x, y: y, z: z, blockName: bName, slot: nil, dim: dim)
            map[ref.coordKey] = ref
        case .multiBlockAggregate(let blocks, _, _):
            for b in blocks where map[b.coordKey] == nil {
                map[b.coordKey] = b
            }
        case .wailaSnapshot(let x, let y, let z, let bName, let dim):
            let ref = BoundBlockRef(x: x, y: y, z: z, blockName: bName, slot: nil, dim: dim)
            map[ref.coordKey] = ref
        case .productionChain(let stages):
            for st in stages {
                for b in st.blocks where map[b.coordKey] == nil {
                    map[b.coordKey] = b
                }
            }
        default:
            break
        }
        return map
    }

    /// True if mode 1 (`Blocks / Totals`) has at least one bound block from selection (tray or retained original) or live inspection.
    private var hasResolvedBlocksForComposer: Bool {
        if !selectedRecentBlockIds.isEmpty {
            let origMap = originalBoundRefsByCoord
            let matchesAny = selectedRecentBlockIds.contains { sid in
                dashboardStore.recentInspectedBlocks.contains { $0.id == sid } || origMap[sid] != nil
            }
            if matchesAny { return true }
        }
        return sceneManager.inspectedBlock != nil
    }

    private var allowsSourceModeSwitch: Bool {
        switch draftKind {
        case .sectionLabel, .wailaThumbnail, .productionChain, .runway:
            return false
        case .graph, .progressBar, .metricText, .statusBadge:
            return true
        }
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    dashboardSelectorSection
                    if let active = dashboardStore.activeDashboard {
                        Divider()
                        widgetComposerSection(for: active)
                            .id("composerTop")
                        Divider()
                        widgetListSection(for: active, scrollProxy: scrollProxy)
                    }
                }
                .padding(20)
            }
        }
        .onChange(of: dashboardStore.activeDashboardId) { _, newId in
            if renamingDashboardId != newId {
                renamingDashboardId = nil
            }
            confirmDeleteDashboardId = nil
            resetComposer()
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
                    .onSubmit {
                        createNewBlankGuiFromInput()
                    }

                Button {
                    createNewBlankGuiFromInput()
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
                    renamingDashboardId = nil
                    confirmDeleteDashboardId = nil
                    resetComposer()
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

            // Wave 3 1-Tap Starter Blueprints Strip (Apple HIG >= 48pt targets, auto-binds recentInspectedBlocks & pops out!)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.stars")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.cyan)
                    Text("Starter Blueprints (1-Tap Spawn)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.secondary)
                    Spacer(minLength: 4)
                    if !dashboardStore.recentInspectedBlocks.isEmpty {
                        Text("Auto-binds \(dashboardStore.recentInspectedBlocks.count) recent block\(dashboardStore.recentInspectedBlocks.count == 1 ? "" : "s")")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.cyan)
                    }
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(DashboardBlueprintKind.allCases) { bp in
                        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                        Button {
                            renamingDashboardId = nil
                            confirmDeleteDashboardId = nil
                            resetComposer()
                            let created = dashboardStore.createStarterBlueprint(bp, defaultDim: sceneManager.currentDimension)
                            _ = wm.popOutDashboard(created)
                            wm.showToast("Spawned \"\(created.title)\"", canUndo: false)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: bp.icon)
                                    .font(.callout.weight(.bold))
                                    .foregroundStyle(bp.accent.color)
                                    .frame(width: 32, height: 32)
                                    .background(bp.accent.color.opacity(0.18), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bp.title)
                                        .font(.callout.weight(.bold))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    Text(bp.subtitle)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                            .background(bp.accent.color.opacity(0.09), in: cardShape)
                            .overlay(
                                cardShape.strokeBorder(bp.accent.color.opacity(0.32), lineWidth: 1.0)
                            )
                        }
                        .buttonStyle(.plain)
                        .contentShape(.hoverEffect, cardShape)
                        .hoverEffect(.highlight)
                        .help("Create and spawn \"\(bp.title)\" starter blueprint")
                    }
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))

            // Saved GUIs list (strictly vertical, zero sidescrolling)
            ForEach(dashboardStore.dashboards) { dash in
                let isSelected = (dashboardStore.activeDashboard?.id == dash.id)
                HStack(spacing: 12) {
                    if renamingDashboardId == dash.id {
                        TextField("GUI Title", text: $renameGuiDraft)
                            .textFieldStyle(.roundedBorder)
                            .focused($isRenameGuiFieldFocused)
                            .onSubmit {
                                commitDashboardRename(dashId: dash.id)
                            }
                        WMHigIconButton(systemImage: "checkmark", label: "Save GUI Title", tint: Color.accentColor.opacity(0.22), foreground: Color.accentColor) {
                            commitDashboardRename(dashId: dash.id)
                        }
                        WMHigIconButton(systemImage: "xmark", label: "Cancel Rename", tint: Color.secondary.opacity(0.16)) {
                            renamingDashboardId = nil
                        }
                    } else {
                        Button {
                            if dashboardStore.activeDashboardId != dash.id {
                                dashboardStore.activeDashboardId = dash.id
                            }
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

                        if confirmDeleteDashboardId == dash.id {
                            Button("Delete", role: .destructive) {
                                let title = dash.title
                                wm.closeDashboardWindowsAcrossModes(dashboardId: dash.id)
                                dashboardStore.deleteDashboard(id: dash.id)
                                confirmDeleteDashboardId = nil
                                renamingDashboardId = nil
                                resetComposer()
                                wm.showToast("Deleted GUI \"\(title)\"", canUndo: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .tint(Color.red)
                            .frame(minHeight: 44)

                            WMHigIconButton(systemImage: "xmark", label: "Cancel Delete", tint: Color.secondary.opacity(0.16)) {
                                confirmDeleteDashboardId = nil
                            }
                        } else {
                            WMHigIconButton(systemImage: "pencil", label: "Rename \(dash.title)", tint: Color.secondary.opacity(0.14)) {
                                renamingDashboardId = dash.id
                                renameGuiDraft = dash.title
                                dashboardStore.activeDashboardId = dash.id
                                isRenameGuiFieldFocused = true
                            }

                            WMHigIconButton(systemImage: "trash", label: "Delete \(dash.title)", tint: Color.red.opacity(0.16), role: .destructive) {
                                confirmDeleteDashboardId = dash.id
                            }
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
            HStack {
                Text(editingWidgetId == nil ? "Add Widget to \"\(dash.title)\"" : "Edit Widget in \"\(dash.title)\"")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(editingWidgetId == nil ? Color.secondary : Color.accentColor)
                Spacer()
                if editingWidgetId != nil {
                    Button("Cancel Edit") {
                        resetComposer()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                Picker("Widget Type", selection: $draftKind) {
                    ForEach(DashboardWidgetKind.allCases) { kind in
                        Label(kind.displayName, systemImage: kind.systemImage).tag(kind)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: draftKind) { _, next in
                    // Do not clobber an existing widget's custom width/source when loading it into the composer!
                    let isOriginalKind = (editingOriginalWidget?.kind == next)
                    if !isOriginalKind {
                        draftColSpan = next.defaultColSpan
                    }
                    switch next {
                    case .wailaThumbnail, .productionChain:
                        draftSourceMode = 1
                        enableThreshold = false
                    case .runway:
                        draftSourceMode = 1
                        if !draftBlockField.supportsRunway {
                            draftBlockField = .fluidLevel
                        }
                    case .sectionLabel:
                        draftSourceMode = 2
                        enableThreshold = false
                    default:
                        if !isOriginalKind && draftSourceMode == 2 {
                            draftSourceMode = selectedRecentBlockIds.isEmpty ? 0 : 1
                        }
                    }
                }

                if allowsSourceModeSwitch {
                    Picker("Data Source", selection: $draftSourceMode) {
                        Text("System Metric").tag(0)
                        Text("Blocks / Totals").tag(1)
                        Text("Static Text").tag(2)
                    }
                    .pickerStyle(.segmented)
                }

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

                        let trayIds = Set(dashboardStore.recentInspectedBlocks.map(\.id))
                        let evictedIds = selectedRecentBlockIds.filter { !trayIds.contains($0) }
                        if !evictedIds.isEmpty {
                            let origMap = originalBoundRefsByCoord
                            let evictedNames = evictedIds.map { origMap[$0]?.blockName ?? $0 }.joined(separator: ", ")
                            HStack(spacing: 8) {
                                Image(systemName: "link")
                                    .foregroundStyle(Color.accentColor)
                                Text("Retaining \(evictedIds.count) bound block\(evictedIds.count == 1 ? "" : "s") outside tray: \(evictedNames)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(2)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        if dashboardStore.recentInspectedBlocks.isEmpty {
                            if let blk = sceneManager.inspectedBlock {
                                Text("Active Block: \(blk.name) (\(blk.x), \(blk.y), \(blk.z))")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            } else if editingOriginalWidget?.source.allBoundCoords.isEmpty ?? true {
                                Text("Pinch tanks, drawers, or batteries in your world to populate the Mix & Match tray.")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            ForEach(dashboardStore.recentInspectedBlocks.prefix(16)) { entry in
                                let orderIndex = selectedRecentBlockIds.firstIndex(of: entry.id)
                                let isPicked = orderIndex != nil
                                Button {
                                    if let idx = orderIndex {
                                        selectedRecentBlockIds.remove(at: idx)
                                    } else {
                                        let wasEmpty = selectedRecentBlockIds.isEmpty
                                        selectedRecentBlockIds.append(entry.id)
                                        // Only auto-pick field on first block selection so manual field choice isn't overwritten!
                                        if wasEmpty {
                                            switch entry.category {
                                            case .fluid: draftBlockField = .fluidLevel
                                            case .item: draftBlockField = .storageCount
                                            case .power: draftBlockField = .energyCharge
                                            case .machine: draftBlockField = (draftKind == .runway) ? .fluidLevel : .machineProgress
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        if let idx = orderIndex {
                                            Text("\(idx + 1)")
                                                .font(.caption2.monospacedDigit().bold())
                                                .foregroundStyle(Color.black)
                                                .frame(width: 20, height: 20)
                                                .background(Color.accentColor, in: Circle())
                                        } else {
                                            Image(systemName: "circle")
                                                .foregroundStyle(Color.secondary)
                                        }
                                        Image(systemName: entry.category.systemImage)
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.name)
                                                .font(.callout.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            let slotSummary = entry.drawerSlotNames.isEmpty
                                                ? ""
                                                : " · " + entry.drawerSlotNames.prefix(4).joined(separator: ", ")
                                            Text("(\(entry.x), \(entry.y), \(entry.z))\(slotSummary)")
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

                        if draftKind != .wailaThumbnail {
                            let allowedFields: [BlockFieldExtractor] = draftKind == .runway
                                ? BlockFieldExtractor.allCases.filter(\.supportsRunway)
                                : BlockFieldExtractor.allCases
                            Picker("Field to Read", selection: $draftBlockField) {
                                ForEach(allowedFields) { f in
                                    Text(f.displayName).tag(f)
                                }
                            }
                            .pickerStyle(.menu)
                            .onChange(of: draftBlockField) { _, next in
                                if next != .storageCount {
                                    draftDrawerSlot = -1
                                }
                                if !next.supportsThresholdPercent {
                                    enableThreshold = false
                                }
                            }
                        }

                        if selectedRecentBlockIds.count >= 2 && draftKind != .productionChain && draftKind != .wailaThumbnail {
                            Picker("Combine Mode", selection: $draftAggregateOp) {
                                ForEach(AggregateOp.allCases) { op in
                                    Text(op.displayName).tag(op)
                                }
                            }
                            .pickerStyle(.menu)
                        }

                        if draftBlockField == .storageCount && draftKind != .wailaThumbnail {
                            let firstPickedSlotNames: [String] = {
                                guard let firstId = selectedRecentBlockIds.first,
                                      let entry = dashboardStore.recentInspectedBlocks.first(where: { $0.id == firstId }) else {
                                    return []
                                }
                                return entry.drawerSlotNames
                            }()
                            Picker("Drawer Slot", selection: $draftDrawerSlot) {
                                Text("Auto / First Item").tag(-1)
                                Text(slotMenuLabel(index: 0, pos: "Top-Left", names: firstPickedSlotNames)).tag(0)
                                Text(slotMenuLabel(index: 1, pos: "Bottom-Left", names: firstPickedSlotNames)).tag(1)
                                Text(slotMenuLabel(index: 2, pos: "Top-Right", names: firstPickedSlotNames)).tag(2)
                                Text(slotMenuLabel(index: 3, pos: "Bottom-Right", names: firstPickedSlotNames)).tag(3)
                            }
                            .pickerStyle(.menu)
                        }
                    }
                } else if draftSourceMode == 2 {
                    TextField("Subtitle / Body Text (optional)", text: $draftStaticBody)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.weight(.medium))
                }

                // Wave 2 Optional Threshold Alarm Rule (shown only for percentage-capable block fields)
                if canConfigureThreshold {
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
                        Picker("Alarm Severity", selection: $thresholdSeverity) {
                            Text("Warning").tag(ThresholdSeverity.warn)
                            Text("Critical").tag(ThresholdSeverity.critical)
                        }
                        .pickerStyle(.segmented)
                        Toggle("Spawn 3D Alert Beacon in World", isOn: $thresholdSpawnBeacon)
                            .font(.caption.weight(.semibold))
                    }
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
                        // Preserve exact tap/original order AND any evicted bound blocks outside the 16-item recent tray!
                        let origMap = originalBoundRefsByCoord
                        let effectiveField: BlockFieldExtractor = (draftKind == .runway && !draftBlockField.supportsRunway)
                            ? .fluidLevel
                            : draftBlockField
                        let slotVal: Int? = (effectiveField == .storageCount && draftDrawerSlot >= 0) ? draftDrawerSlot : nil
                        let resolvedSelection: [BoundBlockRef] = selectedRecentBlockIds.compactMap { sid in
                            if let entry = dashboardStore.recentInspectedBlocks.first(where: { $0.id == sid }) {
                                return BoundBlockRef(
                                    x: entry.x, y: entry.y, z: entry.z,
                                    blockName: entry.name,
                                    slot: slotVal,
                                    dim: entry.dim ?? sceneManager.currentDimension
                                )
                            }
                            if let existing = origMap[sid] {
                                return BoundBlockRef(
                                    x: existing.x, y: existing.y, z: existing.z,
                                    blockName: existing.blockName,
                                    slot: slotVal,
                                    dim: existing.dim
                                )
                            }
                            return nil
                        }
                        let boundRefs: [BoundBlockRef] = {
                            if !resolvedSelection.isEmpty {
                                return resolvedSelection
                            }
                            if let blk = sceneManager.inspectedBlock {
                                return [BoundBlockRef(x: blk.x, y: blk.y, z: blk.z, blockName: blk.name, slot: slotVal, dim: sceneManager.currentDimension)]
                            }
                            return []
                        }()

                        if draftKind == .wailaThumbnail, let first = boundRefs.first {
                            source = .wailaSnapshot(
                                x: first.x, y: first.y, z: first.z,
                                blockName: first.blockName,
                                dim: first.dim ?? sceneManager.currentDimension
                            )
                            fallbackLabel = first.blockName
                        } else if draftKind == .productionChain && !boundRefs.isEmpty {
                            // Preserve existing per-stage fields/labels/accents verbatim if user didn't change the picked block set!
                            if let orig = editingOriginalWidget,
                               case .productionChain(let existingStages) = orig.source,
                               selectedRecentBlockIds == originalSelectedBlockIds {
                                source = .productionChain(stages: existingStages)
                            } else {
                                let existingStageByCoord: [String: ChainStageBinding] = {
                                    guard let orig = editingOriginalWidget,
                                          case .productionChain(let existingStages) = orig.source else { return [:] }
                                    var byKey: [String: ChainStageBinding] = [:]
                                    for st in existingStages {
                                        if let firstKey = st.blocks.first?.coordKey, byKey[firstKey] == nil {
                                            byKey[firstKey] = st
                                        }
                                    }
                                    return byKey
                                }()
                                let stages = boundRefs.map { ref -> ChainStageBinding in
                                    if let preserved = existingStageByCoord[ref.coordKey] {
                                        return preserved
                                    }
                                    let entry = dashboardStore.recentInspectedBlocks.first { $0.id == ref.coordKey }
                                    let f: BlockFieldExtractor = {
                                        switch entry?.category {
                                        case .fluid: return .fluidLevel
                                        case .item: return .storageCount
                                        case .power: return .energyCharge
                                        default: return effectiveField
                                        }
                                    }()
                                    return ChainStageBinding(label: ref.blockName, blocks: [ref], field: f, accent: draftAccent)
                                }
                                source = .productionChain(stages: stages)
                            }
                            fallbackLabel = "Production Chain"
                        } else if boundRefs.count >= 2 || slotVal != nil {
                            source = .multiBlockAggregate(blocks: boundRefs, field: effectiveField, op: draftAggregateOp)
                            fallbackLabel = boundRefs.count >= 2 ? "Total \(effectiveField.displayName)" : (boundRefs.first?.blockName ?? "Drawer")
                        } else if let first = boundRefs.first {
                            source = .worldBlock(
                                x: first.x, y: first.y, z: first.z,
                                blockName: first.blockName,
                                field: effectiveField,
                                dim: first.dim ?? sceneManager.currentDimension
                            )
                            fallbackLabel = first.blockName
                        } else {
                            source = .staticText("Unassigned Block")
                            fallbackLabel = "Unassigned"
                        }
                    } else {
                        let bodyTxt = draftStaticBody.trimmingCharacters(in: .whitespacesAndNewlines)
                        let lblTxt = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        source = .staticText(bodyTxt)
                        fallbackLabel = lblTxt.isEmpty ? (bodyTxt.isEmpty ? "Factory Section" : bodyTxt) : lblTxt
                    }
                    let finalLabel = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    let alarmRule: DashboardThresholdRule? = (enableThreshold && source.supportsThresholdPercent)
                        ? DashboardThresholdRule(
                            comparator: thresholdComp,
                            thresholdPercent: thresholdPercent,
                            severity: thresholdSeverity,
                            spawn3DBeacon: thresholdSpawnBeacon
                        )
                        : nil
                    if let editId = editingWidgetId {
                        let updated = DashboardWidget(
                            id: editId,
                            kind: draftKind,
                            label: finalLabel.isEmpty ? fallbackLabel : finalLabel,
                            subtitle: editingOriginalWidget?.subtitle ?? "",
                            accent: draftAccent,
                            colSpan: draftColSpan,
                            source: source,
                            threshold: alarmRule
                        )
                        dashboardStore.updateWidget(in: dash.id, widget: updated)
                        wm.showToast("Updated \"\(updated.label)\"", canUndo: false)
                    } else {
                        let widget = DashboardWidget(
                            kind: draftKind,
                            label: finalLabel.isEmpty ? fallbackLabel : finalLabel,
                            accent: draftAccent,
                            colSpan: draftColSpan,
                            source: source,
                            threshold: alarmRule
                        )
                        dashboardStore.addWidget(to: dash.id, widget: widget)
                    }
                    resetComposer()
                } label: {
                    Label(editingWidgetId == nil ? "Add Widget" : "Save Widget Changes", systemImage: editingWidgetId == nil ? "plus.circle.fill" : "checkmark.circle.fill")
                        .font(.callout.weight(.bold))
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .contentShape(.hoverEffect, Capsule())
                .hoverEffect(.highlight)
                .disabled(draftSourceMode == 1 && !hasResolvedBlocksForComposer)

                if draftSourceMode == 1 && !hasResolvedBlocksForComposer {
                    Text("Pinch any block in your 3D world first so it can be bound to this widget.")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
        }
    }

    // MARK: - 3. Widget Stack List (Reorder, Span Toggle, Confirmed Delete)

    private func widgetListSection(for dash: CustomDashboardSpec, scrollProxy: ScrollViewProxy) -> some View {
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

                        WMHigIconButton(systemImage: "pencil", label: "Edit \(w.label)", tint: Color.accentColor.opacity(0.16), foreground: Color.accentColor) {
                            loadWidgetIntoComposer(w)
                            withAnimation(.easeInOut(duration: 0.22)) {
                                scrollProxy.scrollTo("composerTop", anchor: .top)
                            }
                        }

                        WMHigIconButton(systemImage: w.colSpan == 2 ? "rectangle.split.2x1" : "rectangle", label: "Toggle Width", tint: Color.secondary.opacity(0.14)) {
                            dashboardStore.toggleWidgetColSpan(in: dash.id, widgetId: w.id)
                        }

                        WMHigIconButton(systemImage: "trash", label: "Delete \(w.label)", tint: Color.red.opacity(0.16), role: .destructive) {
                            if editingWidgetId == w.id { resetComposer() }
                            dashboardStore.removeWidget(from: dash.id, widgetId: w.id)
                            wm.showToast("Removed \"\(w.label)\"", canUndo: false)
                        }
                    }
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous))
                }
            }
        }
    }

    // MARK: - Helpers

    private func createNewBlankGuiFromInput() {
        let trimmed = newGuiTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingDashboardId = nil
        confirmDeleteDashboardId = nil
        resetComposer()
        _ = dashboardStore.createBlankDashboard(title: trimmed.isEmpty ? "Custom GUI \(dashboardStore.dashboards.count + 1)" : trimmed)
        newGuiTitle = ""
    }

    private func commitDashboardRename(dashId: String) {
        let trimmed = renameGuiDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        dashboardStore.renameDashboard(id: dashId, title: trimmed)
        if !trimmed.isEmpty {
            wm.syncDashboardTitleAcrossModes(dashboardId: dashId, title: trimmed)
        }
        renamingDashboardId = nil
    }

    private func slotMenuLabel(index: Int, pos: String, names: [String]) -> String {
        if index < names.count && !names[index].isEmpty {
            return "Slot \(index) (\(pos)): \(names[index])"
        }
        return "Slot \(index) (\(pos))"
    }

    private func loadWidgetIntoComposer(_ w: DashboardWidget) {
        editingWidgetId = w.id
        editingOriginalWidget = w
        draftKind = w.kind
        draftLabel = w.label
        draftAccent = w.accent
        draftColSpan = w.colSpan
        draftDrawerSlot = -1
        draftStaticBody = ""
        selectedRecentBlockIds = []
        switch w.source {
        case .systemMetric(let metric):
            draftSourceMode = 0
            draftMetric = metric
        case .worldBlock(let x, let y, let z, _, let field, _):
            draftSourceMode = 1
            draftBlockField = (w.kind == .runway && !field.supportsRunway) ? .fluidLevel : field
            selectedRecentBlockIds = ["\(x),\(y),\(z)"]
        case .multiBlockAggregate(let blocks, let field, let op):
            draftSourceMode = 1
            draftBlockField = (w.kind == .runway && !field.supportsRunway) ? .fluidLevel : field
            draftAggregateOp = op
            draftDrawerSlot = blocks.first?.slot ?? -1
            selectedRecentBlockIds = blocks.map(\.coordKey)
        case .wailaSnapshot(let x, let y, let z, _, _):
            draftSourceMode = 1
            selectedRecentBlockIds = ["\(x),\(y),\(z)"]
        case .productionChain(let stages):
            draftSourceMode = 1
            selectedRecentBlockIds = stages.flatMap { $0.blocks.map(\.coordKey) }
        case .staticText(let body):
            draftSourceMode = 2
            draftStaticBody = body
        }
        originalSelectedBlockIds = selectedRecentBlockIds
        if let rule = w.threshold, w.source.supportsThresholdPercent {
            enableThreshold = true
            thresholdComp = rule.comparator
            thresholdPercent = rule.thresholdPercent
            thresholdSeverity = rule.severity
            thresholdSpawnBeacon = rule.spawn3DBeacon
        } else {
            enableThreshold = false
            thresholdComp = .below
            thresholdPercent = 20.0
            thresholdSeverity = .warn
            thresholdSpawnBeacon = true
        }
    }

    private func resetComposer() {
        editingWidgetId = nil
        editingOriginalWidget = nil
        originalSelectedBlockIds.removeAll()
        draftLabel = ""
        draftStaticBody = ""
        draftDrawerSlot = -1
        selectedRecentBlockIds.removeAll()
        enableThreshold = false
        thresholdComp = .below
        thresholdPercent = 20.0
        thresholdSeverity = .warn
        thresholdSpawnBeacon = true
    }
}
