import Foundation
import CoreGraphics
import simd

/// Detached 3D Spatial Window Manager owning all in-app HUD/GUI/UI panels,
/// independent of visionOS `WindowGroup` placement rules.
///
/// Supports:
/// - Close, Minimize (to Spatial Dock), Restore, Focus / Z-Order
/// - Full 3D Grab (top pill + direct title-bar grab) with Tabletop soft-clamping
/// - Dual Bottom-Left & Bottom-Right Corner Resize with proportional GPU scaling (`0.55x`–`2.10x`)
/// - 4-edge magnetic Snap & Dock (with auto height-matching) + Center-Drop Tab Stacking
/// - True compact 1-row `.statusBar` HUD strips + Multi-instance 3D pinned machine monitors
/// - Per-mode layout persistence via `UserDefaults` + 1-tap Presets (`Default`, `Factory Monitor`, `Minimal HUD`)
@MainActor
final class SpatialWindowManager: ObservableObject {
    @Published var windows: [SpatialWindow] = []
    @Published var activeSnapPreview: SnapCandidate? = nil
    @Published var draggingWindowId: String? = nil
    @Published var resizingWindowId: String? = nil

    /// Non-published live drag/resize transforms mutated at 90 Hz directly onto RealityKit entities
    /// without firing SwiftUI `objectWillChange` re-renders! Committed into `windows` on gesture end.
    var livePositions: [String: SIMD3<Float>] = [:]
    var liveScales: [String: CGFloat] = [:]
    var liveSnapPreview: SnapCandidate? = nil

    /// Callback fired when a specific window is closed (e.g. main WAILA Inspector sends `{"cancel":true}`).
    var onWindowClosed: ((SpatialWindowKind) -> Void)?
    /// Callback fired when the user taps the Recenter UI button on the Dock Pill (1:1 Space).
    var onRecenterWorkspace: (() -> Void)?

    private(set) var activeMode: SpatialViewMode = .tabletop
    private var savedModeLayouts: [SpatialViewMode: [String: SpatialWindowPlacement]] = [:]
    private static let persistenceKey = "gtnhvision.spatialLayouts.v2"

    /// Physical gap between docked window borders in workspace-local meters (~1.4 cm).
    private let dockGapMeters: Float = 0.014
    /// Distance within which touching sides/top magnetically snap (~8.5 cm).
    private let snapThresholdMeters: Float = 0.085
    /// Distance from another window's center/title-bar that triggers Tab Merge (~11 cm).
    private let tabMergeRadiusMeters: Float = 0.115
    /// Max Z difference allowed for magnetic edge snapping (~28 cm).
    private let snapMaxZDiffMeters: Float = 0.28
    /// Pull distance required to break a docked child free from its parent (~7.0 cm).
    private let undockBreakawayMeters: Float = 0.070

    private var nextZOrder: Int = 10

    // Active drag & resize snapshots
    private var dragStartPositions: [String: SIMD3<Float>] = [:]
    private var dragMovedClusterIds: Set<String> = []
    private var dragWasDockedChild: Bool = false
    private var resizeCorner: ResizeCorner = .bottomRight
    private var resizeStartScale: CGFloat = 1.0
    private var resizeStartPos: SIMD3<Float> = .zero
    private var resizeStartHalfSize: SIMD2<Float> = .zero

    init() {
        windows = SpatialWindowKind.allCases.enumerated().map { idx, kind in
            SpatialWindow(
                id: kind.rawValue,
                kind: kind,
                title: kind.defaultTitle,
                baseSize: kind.baseSize,
                userScale: 1.0,
                position: kind.defaultPosition,
                isOpen: kind == .controls,
                isMinimized: false,
                pinMode: .floating,
                dockedTo: nil,
                tabParentId: nil,
                activeTabId: nil,
                pinnedInspectSnapshot: nil,
                zOrder: idx + 1
            )
        }
        loadPersistedLayouts()
        applySavedLayoutIfPresent(for: .tabletop)
    }

    // MARK: - Window Queries & Lifecycle

    func window(id: String) -> SpatialWindow? {
        windows.first { $0.id == id }
    }

    func window(kind: SpatialWindowKind) -> SpatialWindow? {
        windows.first { $0.id == kind.rawValue }
    }

    var visibleWindows: [SpatialWindow] {
        windows.filter { $0.isVisibleInSpace }
    }

    var minimizedWindows: [SpatialWindow] {
        windows.filter { $0.isOpen && $0.isMinimized && $0.tabParentId == nil }
    }

    var pinnedCopies: [SpatialWindow] {
        windows.filter { $0.isPinnedCopy && $0.isOpen }
    }

    var hasWorldPinnedWindows: Bool {
        windows.contains {
            if !$0.isVisibleInSpace { return false }
            if case .worldObject = $0.pinMode { return true }
            return false
        }
    }

    /// Returns `[host] + childTabs` when a window hosts merged tabs.
    func tabMembers(for hostId: String) -> [SpatialWindow] {
        guard let host = window(id: hostId) else { return [] }
        let children = windows.filter { $0.tabParentId == hostId && $0.isOpen }
        return [host] + children
    }

    /// Returns the currently selected tab window inside a tab host (defaults to the host itself).
    func activeTabWindow(for hostId: String) -> SpatialWindow? {
        guard let host = window(id: hostId) else { return nil }
        if let activeId = host.activeTabId,
           let active = window(id: activeId),
           active.id == hostId || (active.tabParentId == hostId && active.isOpen) {
            return active
        }
        return host
    }

    func setActiveMode(_ mode: SpatialViewMode) {
        guard activeMode != mode else { return }
        snapshotCurrentModeLayout()
        activeMode = mode

        if !applySavedLayoutIfPresent(for: mode) {
            for i in windows.indices where !windows[i].isPinnedCopy {
                windows[i].position = windows[i].kind.defaultPosition
                windows[i].userScale = 1.0
                windows[i].dockedTo = nil
                windows[i].tabParentId = nil
                windows[i].activeTabId = nil
            }
        }
        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        recomputeDockedLayout()
    }

    func open(_ kind: SpatialWindowKind) {
        guard let idx = index(of: kind.rawValue) else { return }
        let wasClosed = !windows[idx].isOpen
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        // If this window is merged as a tab inside another host, bring the host forward & select this tab!
        if let hostId = windows[idx].tabParentId, let hostIdx = index(of: hostId) {
            windows[hostIdx].isOpen = true
            windows[hostIdx].isMinimized = false
            windows[hostIdx].activeTabId = windows[idx].id
            windows[hostIdx].zOrder = bumpZ()
        } else if wasClosed && windows[idx].dockedTo == nil {
            windows[idx].position = clampPositionIfTabletop(
                kind.defaultPosition,
                halfW: windows[idx].halfWidthMeters,
                halfH: windows[idx].halfHeightMeters
            )
        }
        recomputeDockedLayout()
        persistLayouts()
    }

    func close(id: String) {
        guard let idx = index(of: id) else { return }
        let win = windows[idx]
        if win.isPinnedCopy {
            windows.remove(at: idx)
            return
        }
        let kind = win.kind
        // If closing a tab host that still has child tabs, promote the first child tab to become the new host!
        let childTabs = windows.filter { $0.tabParentId == id && $0.isOpen }
        if let promoted = childTabs.first, let pIdx = index(of: promoted.id) {
            windows[pIdx].tabParentId = nil
            windows[pIdx].position = win.position
            windows[pIdx].userScale = win.userScale
            windows[pIdx].pinMode = win.pinMode
            windows[pIdx].dockedTo = win.dockedTo
            windows[pIdx].activeTabId = promoted.id
            for other in childTabs.dropFirst() {
                if let oIdx = index(of: other.id) {
                    windows[oIdx].tabParentId = promoted.id
                }
            }
            // Re-point any windows docked to the old host onto the promoted host
            for i in windows.indices where windows[i].dockedTo?.targetId == id {
                if let oldLink = windows[i].dockedTo {
                    windows[i].dockedTo = DockLink(
                        targetId: promoted.id,
                        edge: oldLink.edge,
                        alignOffset: oldLink.alignOffset
                    )
                }
            }
        } else {
            detachChildren(of: id)
        }

        windows[idx].isOpen = false
        windows[idx].isMinimized = false
        windows[idx].dockedTo = nil
        windows[idx].tabParentId = nil
        windows[idx].activeTabId = nil
        if activeSnapPreview?.sourceId == id || activeSnapPreview?.targetId == id {
            activeSnapPreview = nil
        }
        onWindowClosed?(kind)
        recomputeDockedLayout()
        persistLayouts()
    }

    func close(_ kind: SpatialWindowKind) {
        close(id: kind.rawValue)
    }

    func minimize(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].isMinimized = true
        windows[idx].dockedTo = nil
        detachChildren(of: id)
        if activeSnapPreview?.sourceId == id || activeSnapPreview?.targetId == id {
            activeSnapPreview = nil
        }
        persistLayouts()
    }

    func restore(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        recomputeDockedLayout()
        persistLayouts()
    }

    func toggle(_ kind: SpatialWindowKind) {
        guard let win = window(kind: kind) else { return }
        if let hostId = win.tabParentId, let host = window(id: hostId) {
            if !host.isVisibleInSpace {
                restore(id: hostId)
                selectTab(hostId: hostId, tabId: win.id)
            } else if host.activeTabId != win.id {
                selectTab(hostId: hostId, tabId: win.id)
            } else {
                minimize(id: hostId)
            }
            return
        }
        if !win.isOpen {
            open(kind)
        } else if win.isMinimized {
            restore(id: win.id)
        } else {
            minimize(id: win.id)
        }
    }

    func undock(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].dockedTo = nil
        persistLayouts()
    }

    // MARK: - Tab Stacking

    func mergeIntoTab(sourceId: String, targetId: String) {
        guard sourceId != targetId,
              let srcIdx = index(of: sourceId),
              let dstIdx = index(of: targetId),
              !windows[srcIdx].isPinnedCopy,
              !windows[dstIdx].isPinnedCopy else { return }

        // Ensure target is a top-level host
        let realHostId = windows[dstIdx].tabParentId ?? targetId
        guard realHostId != sourceId, let hostIdx = index(of: realHostId) else { return }

        // Detach any edge-docked children of the source before merging into tab
        windows[srcIdx].dockedTo = nil
        detachChildren(of: sourceId)

        // Move any existing child tabs of sourceId onto realHostId as well
        for i in windows.indices where windows[i].tabParentId == sourceId {
            windows[i].tabParentId = realHostId
        }

        windows[srcIdx].tabParentId = realHostId
        windows[srcIdx].pinMode = .floating
        windows[srcIdx].isOpen = true
        windows[srcIdx].isMinimized = false
        windows[hostIdx].activeTabId = sourceId
        windows[hostIdx].zOrder = bumpZ()
        recomputeDockedLayout()
        persistLayouts()
    }

    func selectTab(hostId: String, tabId: String) {
        guard let hostIdx = index(of: hostId) else { return }
        windows[hostIdx].activeTabId = tabId
        windows[hostIdx].zOrder = bumpZ()
    }

    func detachTab(tabId: String) {
        guard let idx = index(of: tabId), let hostId = windows[idx].tabParentId else { return }
        let hostPos = window(id: hostId)?.position ?? windows[idx].kind.defaultPosition
        let hostHalfW = window(id: hostId)?.halfWidthMeters ?? 0.16
        windows[idx].tabParentId = nil
        windows[idx].dockedTo = nil
        windows[idx].pinMode = .floating
        let offsetPos = SIMD3<Float>(
            hostPos.x + hostHalfW + windows[idx].halfWidthMeters + 0.035,
            hostPos.y - 0.02,
            hostPos.z + 0.03
        )
        windows[idx].position = clampPositionIfTabletop(
            offsetPos,
            halfW: windows[idx].halfWidthMeters,
            halfH: windows[idx].halfHeightMeters
        )
        windows[idx].zOrder = bumpZ()

        if let hostIdx = index(of: hostId), windows[hostIdx].activeTabId == tabId {
            windows[hostIdx].activeTabId = hostId
        }
        persistLayouts()
    }

    // MARK: - Pin Modes & Multi-Instance 3D Machine Monitors

    /// Sets or cycles pin mode: Floating -> Status Bar HUD -> 3D World Object (if a target block exists) -> Floating.
    func cyclePinMode(id: String, worldBlock: (x: Int, y: Int, z: Int)?) {
        guard let idx = index(of: id) else { return }
        switch windows[idx].pinMode {
        case .floating:
            setPinMode(id: id, mode: .statusBar)
        case .statusBar:
            if let blk = worldBlock {
                setPinMode(id: id, mode: .worldObject(x: blk.x, y: blk.y, z: blk.z))
            } else {
                setPinMode(id: id, mode: .floating)
            }
        case .worldObject:
            setPinMode(id: id, mode: .floating)
        }
    }

    func setPinMode(id: String, mode: SpatialPinMode) {
        guard let idx = index(of: id) else { return }
        windows[idx].pinMode = mode
        if mode != .floating {
            windows[idx].dockedTo = nil
            detachChildren(of: id)
            // Pop out any merged child tabs if this host gets pinned
            for i in windows.indices where windows[i].tabParentId == id {
                windows[i].tabParentId = nil
            }
            windows[idx].activeTabId = nil
        }
        recomputeDockedLayout()
        persistLayouts()
    }

    /// Spawns (or refreshes) a dedicated persistent 3D WAILA card pinned above a specific machine coordinate,
    /// allowing multiple multiblock monitors (EBF, Vacuum Freezer, LSC, AssLine) to stay open simultaneously!
    func pinInspectorCopyIn3D(result: InspectResult) {
        let copyId = "pinned-inspector-\(result.x)-\(result.y)-\(result.z)"
        if let idx = index(of: copyId) {
            windows[idx].title = result.name
            windows[idx].pinnedInspectSnapshot = result
            windows[idx].pinMode = .worldObject(x: result.x, y: result.y, z: result.z)
            windows[idx].isOpen = true
            windows[idx].isMinimized = false
            windows[idx].zOrder = bumpZ()
            return
        }
        let card = SpatialWindow(
            id: copyId,
            kind: .inspector,
            title: result.name,
            baseSize: SpatialWindowKind.inspector.baseSize,
            userScale: 0.90,
            position: SpatialWindowKind.inspector.defaultPosition,
            isOpen: true,
            isMinimized: false,
            pinMode: .worldObject(x: result.x, y: result.y, z: result.z),
            dockedTo: nil,
            tabParentId: nil,
            activeTabId: nil,
            pinnedInspectSnapshot: result,
            zOrder: bumpZ()
        )
        windows.append(card)
    }

    /// Refreshes any pinned 3D machine card if the user re-inspects that exact block coordinate.
    func updatePinnedCopiesIfMatching(_ result: InspectResult) {
        let copyId = "pinned-inspector-\(result.x)-\(result.y)-\(result.z)"
        if let idx = index(of: copyId) {
            windows[idx].title = result.name
            windows[idx].pinnedInspectSnapshot = result
        }
    }

    func clearAllPinnedCopies() {
        windows.removeAll { $0.isPinnedCopy }
    }

    func focus(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].zOrder = bumpZ()
    }

    // MARK: - Presets & Reset

    func applyPreset(_ preset: SpatialLayoutPreset) {
        // Clear docks & tabs across built-in panels first (preserve any explicit 3D machine pins)
        for i in windows.indices where !windows[i].isPinnedCopy {
            windows[i].dockedTo = nil
            windows[i].tabParentId = nil
            windows[i].activeTabId = nil
            windows[i].isMinimized = false
            windows[i].userScale = 1.0
            windows[i].pinMode = .floating
            windows[i].position = windows[i].kind.defaultPosition
        }

        switch preset {
        case .defaultLayout:
            if let c = index(of: SpatialWindowKind.controls.rawValue) {
                windows[c].isOpen = true
                windows[c].position = SIMD3<Float>(-0.50, 0.02, 0.0)
            }
            if let w = index(of: SpatialWindowKind.inspector.rawValue) {
                windows[w].isOpen = false
                windows[w].position = SIMD3<Float>(0.46, 0.08, 0.0)
            }
            if let a = index(of: SpatialWindowKind.alerts.rawValue) {
                windows[a].isOpen = false
                windows[a].position = SIMD3<Float>(0.46, -0.22, 0.0)
            }

        case .factoryMonitor:
            if let c = index(of: SpatialWindowKind.controls.rawValue) {
                windows[c].isOpen = true
                windows[c].position = SIMD3<Float>(-0.50, 0.02, 0.0)
                windows[c].userScale = 0.96
            }
            if let w = index(of: SpatialWindowKind.inspector.rawValue) {
                windows[w].isOpen = true
                windows[w].position = SIMD3<Float>(0.48, 0.14, 0.0)
                windows[w].userScale = 0.94
            }
            if let a = index(of: SpatialWindowKind.alerts.rawValue) {
                windows[a].isOpen = true
                windows[a].userScale = 0.94
                windows[a].dockedTo = DockLink(
                    targetId: SpatialWindowKind.inspector.rawValue,
                    edge: .bottom,
                    alignOffset: 0.0
                )
            }

        case .minimalHUD:
            if let c = index(of: SpatialWindowKind.controls.rawValue) {
                windows[c].isOpen = true
                windows[c].pinMode = .statusBar
            }
            if let a = index(of: SpatialWindowKind.alerts.rawValue) {
                windows[a].isOpen = true
                windows[a].pinMode = .statusBar
            }
            if let w = index(of: SpatialWindowKind.inspector.rawValue) {
                windows[w].isOpen = false
                windows[w].pinMode = .floating
                windows[w].position = SIMD3<Float>(0.44, 0.06, 0.0)
            }
        }

        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
        recomputeDockedLayout()
        persistLayouts()
    }

    func resetLayout() {
        applyPreset(.defaultLayout)
    }

    // MARK: - 3D Grab & Edge-to-Edge Magnetic Snap / Tab Stacking

    func currentPosition(for win: SpatialWindow) -> SIMD3<Float> {
        livePositions[win.id] ?? win.position
    }

    func currentScale(for win: SpatialWindow) -> CGFloat {
        liveScales[win.id] ?? win.userScale
    }

    func beginDrag(id: String) {
        guard let idx = index(of: id) else { return }
        if windows[idx].pinMode != .floating {
            windows[idx].pinMode = .floating
        }
        focus(id: id)
        draggingWindowId = id
        liveSnapPreview = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        dragStartPositions.removeAll()
        livePositions.removeAll()
        dragWasDockedChild = windows[idx].dockedTo != nil

        if dragWasDockedChild {
            dragMovedClusterIds = [id]
        } else {
            dragMovedClusterIds = collectSubtree(rootId: id)
        }
        for cid in dragMovedClusterIds {
            if let w = window(id: cid) {
                dragStartPositions[cid] = w.position
                livePositions[cid] = w.position
            }
        }
    }

    func updateDrag(id: String, deltaWorkspace: SIMD3<Float>) {
        guard draggingWindowId == id, let idx = index(of: id),
              let startPos = dragStartPositions[id] else { return }

        if dragWasDockedChild && windows[idx].dockedTo != nil {
            if simd_length(deltaWorkspace) >= undockBreakawayMeters {
                windows[idx].dockedTo = nil
                dragWasDockedChild = false
                dragMovedClusterIds = collectSubtree(rootId: id)
                for cid in dragMovedClusterIds where dragStartPositions[cid] == nil {
                    if let w = window(id: cid) {
                        dragStartPositions[cid] = w.position - deltaWorkspace
                    }
                }
            } else {
                livePositions[id] = startPos + deltaWorkspace * 0.25
                return
            }
        }

        let win = windows[idx]
        let unclamped = startPos + deltaWorkspace
        let proposedPos = clampPositionIfTabletop(unclamped, halfW: win.halfWidthMeters, halfH: win.halfHeightMeters)
        let appliedDelta = proposedPos - startPos

        livePositions[id] = proposedPos
        for cid in dragMovedClusterIds where cid != id {
            if let cStart = dragStartPositions[cid], let cw = window(id: cid) {
                livePositions[cid] = clampPositionIfTabletop(
                    cStart + appliedDelta,
                    halfW: cw.halfWidthMeters,
                    halfH: cw.halfHeightMeters
                )
            }
        }

        let candidate = findBestSnapCandidate(for: id, proposedPos: proposedPos, excluding: dragMovedClusterIds)
        liveSnapPreview = candidate
        if activeSnapPreview?.targetId != candidate?.targetId || activeSnapPreview?.kind != candidate?.kind {
            activeSnapPreview = candidate
        }
    }

    func endDrag(id: String) {
        guard draggingWindowId == id else { return }
        for (cid, pos) in livePositions {
            if let cIdx = index(of: cid) {
                windows[cIdx].position = clampPositionIfTabletop(
                    pos,
                    halfW: windows[cIdx].halfWidthMeters,
                    halfH: windows[cIdx].halfHeightMeters
                )
            }
        }
        if let snap = liveSnapPreview, snap.sourceId == id, let idx = index(of: id) {
            switch snap.kind {
            case .tabMerge:
                mergeIntoTab(sourceId: id, targetId: snap.targetId)

            case .edge(let edge):
                // Auto-match height cleanly when docking Left/Right if target height is within ±28%
                if (edge == .left || edge == .right), let target = window(id: snap.targetId) {
                    let srcH = max(0.05, windows[idx].heightMeters)
                    let ratio = target.heightMeters / srcH
                    if ratio >= 0.78 && ratio <= 1.28 {
                        let matched = windows[idx].userScale * CGFloat(ratio)
                        windows[idx].userScale = min(max(matched, SpatialWindow.minScale), SpatialWindow.maxScale)
                    }
                }
                let moveDelta = snap.snappedPosition - windows[idx].position
                windows[idx].position = snap.snappedPosition
                windows[idx].dockedTo = DockLink(
                    targetId: snap.targetId,
                    edge: edge,
                    alignOffset: snap.alignOffset
                )
                for cid in dragMovedClusterIds where cid != id {
                    if let cIdx = index(of: cid) {
                        windows[cIdx].position += moveDelta
                    }
                }
                recomputeDockedLayout()
            }
        }
        livePositions.removeAll()
        liveSnapPreview = nil
        draggingWindowId = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        dragStartPositions.removeAll()
        dragMovedClusterIds.removeAll()
        dragWasDockedChild = false
        persistLayouts()
    }

    // MARK: - Dual-Corner Resize (Bottom-Left & Bottom-Right) with Proportional GPU Scaling

    func beginResize(id: String, corner: ResizeCorner = .bottomRight) {
        guard let idx = index(of: id) else { return }
        focus(id: id)
        resizingWindowId = id
        resizeCorner = corner
        resizeStartScale = windows[idx].userScale
        resizeStartPos = windows[idx].position
        resizeStartHalfSize = SIMD2<Float>(windows[idx].halfWidthMeters, windows[idx].halfHeightMeters)
        livePositions.removeAll()
        liveScales.removeAll()
        livePositions[id] = resizeStartPos
        liveScales[id] = resizeStartScale
    }

    func updateResize(id: String, deltaWorkspace: SIMD3<Float>) {
        guard resizingWindowId == id, let idx = index(of: id) else { return }
        let startW = max(0.05, resizeStartHalfSize.x * 2.0)
        let startH = max(0.05, resizeStartHalfSize.y * 2.0)
        // Bottom-right: +X widens, -Y heightens. Bottom-left: -X widens, -Y heightens.
        let widthDelta = (resizeCorner == .bottomRight) ? deltaWorkspace.x : -deltaWorkspace.x
        let ratioX = (startW + widthDelta) / startW
        let ratioY = (startH - deltaWorkspace.y) / startH
        let factor = CGFloat(abs(deltaWorkspace.x) >= abs(deltaWorkspace.y) ? ratioX : ratioY)
        let nextScale = min(max(resizeStartScale * factor, SpatialWindow.minScale), SpatialWindow.maxScale)

        liveScales[id] = nextScale
        let win = windows[idx]
        let newHalfW = Float(win.baseSize.width * nextScale) / SpatialWindow.pointsPerMeter * 0.5
        let newHalfH = Float(win.totalBaseHeightPt * nextScale) / SpatialWindow.pointsPerMeter * 0.5
        let topY = resizeStartPos.y + resizeStartHalfSize.y

        let nextCenterX: Float
        if resizeCorner == .bottomRight {
            let anchorLeftX = resizeStartPos.x - resizeStartHalfSize.x
            nextCenterX = anchorLeftX + newHalfW
        } else {
            let anchorRightX = resizeStartPos.x + resizeStartHalfSize.x
            nextCenterX = anchorRightX - newHalfW
        }
        livePositions[id] = SIMD3<Float>(nextCenterX, topY - newHalfH, resizeStartPos.z)
    }

    func endResize(id: String) {
        guard resizingWindowId == id else { return }
        if let idx = index(of: id) {
            if let s = liveScales[id] { windows[idx].userScale = s }
            if let p = livePositions[id] {
                windows[idx].position = clampPositionIfTabletop(
                    p,
                    halfW: windows[idx].halfWidthMeters,
                    halfH: windows[idx].halfHeightMeters
                )
            }
        }
        livePositions.removeAll()
        liveScales.removeAll()
        resizingWindowId = nil
        recomputeDockedLayout()
        persistLayouts()
    }

    // MARK: - Tabletop Bounds Soft-Clamp

    private func clampPositionIfTabletop(_ pos: SIMD3<Float>, halfW: Float, halfH: Float) -> SIMD3<Float> {
        guard activeMode == .tabletop else { return pos }
        // Keep windows comfortably inside the 1.55m x 1.05m x 1.35m Tabletop volume (workspaceRoot scaled 0.78x)
        let maxX = max(0.32, 0.84 - halfW)
        let maxY = max(0.24, 0.52 - halfH)
        let minY = min(-0.20, -0.44 + halfH)
        return SIMD3<Float>(
            min(max(pos.x, -maxX), maxX),
            min(max(pos.y, minY), maxY),
            min(max(pos.z, -0.32), 0.24)
        )
    }

    // MARK: - Magnetic Edge Snap & Center-Drop Tab Merge Math

    private func findBestSnapCandidate(
        for sourceId: String,
        proposedPos: SIMD3<Float>,
        excluding: Set<String>
    ) -> SnapCandidate? {
        guard let src = window(id: sourceId) else { return nil }

        // 1. Center-Drop Tab Merge check (only for non-ephemeral floating windows without docked children)
        if !src.isPinnedCopy && excluding.count == 1 {
            var bestTab: SnapCandidate? = nil
            var bestTabDist: Float = tabMergeRadiusMeters
            for target in windows where target.isVisibleInSpace
                && target.pinMode == .floating
                && !target.isPinnedCopy
                && !excluding.contains(target.id) {
                if abs(proposedPos.z - target.position.z) > 0.24 { continue }
                let distXY = hypot(proposedPos.x - target.position.x, proposedPos.y - target.position.y)
                let titleBarY = target.position.y + target.halfHeightMeters - 0.025
                let distTitle = hypot(proposedPos.x - target.position.x, proposedPos.y - titleBarY)
                let d = min(distXY, distTitle)
                if d < bestTabDist {
                    bestTabDist = d
                    bestTab = SnapCandidate(
                        sourceId: sourceId,
                        targetId: target.id,
                        kind: .tabMerge,
                        alignOffset: 0,
                        snappedPosition: target.position,
                        highlightCenter: SIMD3<Float>(target.position.x, titleBarY, target.position.z + 0.008),
                        highlightSize: SIMD3<Float>(max(0.12, target.widthMeters * 0.92), 0.012, 0.010)
                    )
                }
            }
            if let bestTab {
                return bestTab
            }
        }

        // 2. 4-Edge Magnetic Docking check
        var best: SnapCandidate? = nil
        var bestDist: Float = snapThresholdMeters

        for target in windows where target.isVisibleInSpace && target.pinMode == .floating && !excluding.contains(target.id) {
            if abs(proposedPos.z - target.position.z) > snapMaxZDiffMeters {
                continue
            }

            let sumHalfW = src.halfWidthMeters + target.halfWidthMeters + dockGapMeters
            let sumHalfH = src.halfHeightMeters + target.halfHeightMeters + dockGapMeters

            // Right edge of target
            let rightX = target.position.x + sumHalfW
            let rightDist = abs(proposedPos.x - rightX)
            let yOverlap = abs(proposedPos.y - target.position.y) <= (src.halfHeightMeters + target.halfHeightMeters + 0.06)
            if yOverlap && rightDist < bestDist {
                bestDist = rightDist
                let alignedY = alignCrossAxis(
                    srcPos: proposedPos.y, srcHalf: src.halfHeightMeters,
                    dstPos: target.position.y, dstHalf: target.halfHeightMeters
                )
                let seamX = target.position.x + target.halfWidthMeters + dockGapMeters * 0.5
                let seamH = min(src.heightMeters, target.heightMeters) * 0.88
                best = SnapCandidate(
                    sourceId: sourceId,
                    targetId: target.id,
                    kind: .edge(.right),
                    alignOffset: alignedY - target.position.y,
                    snappedPosition: SIMD3<Float>(rightX, alignedY, target.position.z),
                    highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                    highlightSize: SIMD3<Float>(0.008, max(0.08, seamH), 0.008)
                )
            }

            // Left edge of target
            let leftX = target.position.x - sumHalfW
            let leftDist = abs(proposedPos.x - leftX)
            if yOverlap && leftDist < bestDist {
                bestDist = leftDist
                let alignedY = alignCrossAxis(
                    srcPos: proposedPos.y, srcHalf: src.halfHeightMeters,
                    dstPos: target.position.y, dstHalf: target.halfHeightMeters
                )
                let seamX = target.position.x - target.halfWidthMeters - dockGapMeters * 0.5
                let seamH = min(src.heightMeters, target.heightMeters) * 0.88
                best = SnapCandidate(
                    sourceId: sourceId,
                    targetId: target.id,
                    kind: .edge(.left),
                    alignOffset: alignedY - target.position.y,
                    snappedPosition: SIMD3<Float>(leftX, alignedY, target.position.z),
                    highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                    highlightSize: SIMD3<Float>(0.008, max(0.08, seamH), 0.008)
                )
            }

            // Top edge of target
            let topY = target.position.y + sumHalfH
            let topDist = abs(proposedPos.y - topY)
            let xOverlap = abs(proposedPos.x - target.position.x) <= (src.halfWidthMeters + target.halfWidthMeters + 0.06)
            if xOverlap && topDist < bestDist {
                bestDist = topDist
                let alignedX = alignCrossAxis(
                    srcPos: proposedPos.x, srcHalf: src.halfWidthMeters,
                    dstPos: target.position.x, dstHalf: target.halfWidthMeters
                )
                let seamY = target.position.y + target.halfHeightMeters + dockGapMeters * 0.5
                let seamW = min(src.widthMeters, target.widthMeters) * 0.88
                best = SnapCandidate(
                    sourceId: sourceId,
                    targetId: target.id,
                    kind: .edge(.top),
                    alignOffset: alignedX - target.position.x,
                    snappedPosition: SIMD3<Float>(alignedX, topY, target.position.z),
                    highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                    highlightSize: SIMD3<Float>(max(0.08, seamW), 0.008, 0.008)
                )
            }

            // Bottom edge of target
            let bottomY = target.position.y - sumHalfH
            let bottomDist = abs(proposedPos.y - bottomY)
            if xOverlap && bottomDist < bestDist {
                bestDist = bottomDist
                let alignedX = alignCrossAxis(
                    srcPos: proposedPos.x, srcHalf: src.halfWidthMeters,
                    dstPos: target.position.x, dstHalf: target.halfWidthMeters
                )
                let seamY = target.position.y - target.halfHeightMeters - dockGapMeters * 0.5
                let seamW = min(src.widthMeters, target.widthMeters) * 0.88
                best = SnapCandidate(
                    sourceId: sourceId,
                    targetId: target.id,
                    kind: .edge(.bottom),
                    alignOffset: alignedX - target.position.x,
                    snappedPosition: SIMD3<Float>(alignedX, bottomY, target.position.z),
                    highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                    highlightSize: SIMD3<Float>(max(0.08, seamW), 0.008, 0.008)
                )
            }
        }

        return best
    }

    private func alignCrossAxis(srcPos: Float, srcHalf: Float, dstPos: Float, dstHalf: Float) -> Float {
        let alignTol: Float = 0.055
        if abs(srcPos - dstPos) < alignTol { return dstPos }
        let highAligned = (dstPos + dstHalf) - srcHalf
        if abs(srcPos - highAligned) < alignTol { return highAligned }
        let lowAligned = (dstPos - dstHalf) + srcHalf
        if abs(srcPos - lowAligned) < alignTol { return lowAligned }
        return srcPos
    }

    private func recomputeDockedLayout() {
        for _ in 0..<4 {
            var changed = false
            for i in windows.indices {
                guard windows[i].isVisibleInSpace, let link = windows[i].dockedTo else { continue }
                guard let parent = window(id: link.targetId), parent.isVisibleInSpace else {
                    windows[i].dockedTo = nil
                    continue
                }
                let src = windows[i]
                let sumW = src.halfWidthMeters + parent.halfWidthMeters + dockGapMeters
                let sumH = src.halfHeightMeters + parent.halfHeightMeters + dockGapMeters
                let expected: SIMD3<Float>
                switch link.edge {
                case .right:
                    expected = SIMD3<Float>(parent.position.x + sumW, parent.position.y + link.alignOffset, parent.position.z)
                case .left:
                    expected = SIMD3<Float>(parent.position.x - sumW, parent.position.y + link.alignOffset, parent.position.z)
                case .top:
                    expected = SIMD3<Float>(parent.position.x + link.alignOffset, parent.position.y + sumH, parent.position.z)
                case .bottom:
                    expected = SIMD3<Float>(parent.position.x + link.alignOffset, parent.position.y - sumH, parent.position.z)
                }
                if simd_distance(windows[i].position, expected) > 0.0005 {
                    windows[i].position = expected
                    changed = true
                }
            }
            if !changed { break }
        }
    }

    // MARK: - Persistence (`UserDefaults`)

    private func snapshotCurrentModeLayout() {
        var snapshot: [String: SpatialWindowPlacement] = [:]
        for win in windows where !win.isPinnedCopy {
            snapshot[win.id] = SpatialWindowPlacement(
                position: win.position,
                userScale: win.userScale,
                dockedTo: win.dockedTo,
                pinMode: win.pinMode,
                isOpen: win.isOpen,
                isMinimized: win.isMinimized,
                tabParentId: win.tabParentId
            )
        }
        savedModeLayouts[activeMode] = snapshot
    }

    @discardableResult
    private func applySavedLayoutIfPresent(for mode: SpatialViewMode) -> Bool {
        guard let restored = savedModeLayouts[mode], !restored.isEmpty else { return false }
        for i in windows.indices where !windows[i].isPinnedCopy {
            if let p = restored[windows[i].id] {
                windows[i].position = clampPositionIfTabletop(
                    p.position,
                    halfW: windows[i].halfWidthMeters,
                    halfH: windows[i].halfHeightMeters
                )
                windows[i].userScale = min(max(CGFloat(p.userScale), SpatialWindow.minScale), SpatialWindow.maxScale)
                windows[i].dockedTo = p.dockedTo
                windows[i].pinMode = p.pinMode
                windows[i].isOpen = p.isOpen
                windows[i].isMinimized = p.isMinimized
                windows[i].tabParentId = p.tabParentId
            }
        }
        return true
    }

    private func persistLayouts() {
        snapshotCurrentModeLayout()
        var stringKeyed: [String: [String: SpatialWindowPlacement]] = [:]
        for (mode, map) in savedModeLayouts {
            stringKeyed[mode.rawValue] = map
        }
        if let data = try? JSONEncoder().encode(stringKeyed) {
            UserDefaults.standard.set(data, forKey: Self.persistenceKey)
        }
    }

    private func loadPersistedLayouts() {
        guard let data = UserDefaults.standard.data(forKey: Self.persistenceKey),
              let decoded = try? JSONDecoder().decode([String: [String: SpatialWindowPlacement]].self, from: data) else {
            return
        }
        for (k, v) in decoded {
            if let mode = SpatialViewMode(rawValue: k) {
                savedModeLayouts[mode] = v
            }
        }
    }

    // MARK: - Helpers

    private func collectSubtree(rootId: String) -> Set<String> {
        var result: Set<String> = [rootId]
        var frontier: [String] = [rootId]
        while let current = frontier.popLast() {
            for w in windows where w.dockedTo?.targetId == current && !result.contains(w.id) {
                result.insert(w.id)
                frontier.append(w.id)
            }
        }
        return result
    }

    private func detachChildren(of parentId: String) {
        for i in windows.indices where windows[i].dockedTo?.targetId == parentId {
            windows[i].dockedTo = nil
        }
    }

    private func index(of id: String) -> Int? {
        windows.firstIndex { $0.id == id }
    }

    private func bumpZ() -> Int {
        nextZOrder += 1
        return nextZOrder
    }
}
