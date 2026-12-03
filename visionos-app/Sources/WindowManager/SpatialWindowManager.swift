import Foundation
import CoreGraphics
import simd

/// Detached 3D Spatial Window Manager owning all in-app HUD/GUI/UI panels,
/// independent of visionOS `WindowGroup` placement rules.
///
/// Supports:
/// - Close, Minimize (to Spatial Dock), Restore, Focus / Z-Order
/// - Full 3D Grab (X/Y/Z) moving docked clusters together or breaking away on pull
/// - Bottom-right Corner Resize with proportional dynamic content scaling (`0.55x`–`2.10x`)
/// - 4-edge magnetic Snap & Dock (Left, Right, Top, Bottom) with live seam preview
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

    /// Callback fired when a specific window is closed (e.g. WAILA Inspector sends `{"cancel":true}`).
    var onWindowClosed: ((SpatialWindowKind) -> Void)?
    /// Callback fired when the user taps the Recenter UI button on the Dock Pill (1:1 Space).
    var onRecenterWorkspace: (() -> Void)?

    private(set) var activeMode: SpatialViewMode = .tabletop
    private var savedModeLayouts: [SpatialViewMode: [String: SpatialWindowPlacement]] = [:]

    /// Physical gap between docked window borders in workspace-local meters (~1.4 cm).
    private let dockGapMeters: Float = 0.014
    /// Distance within which touching sides/top magnetically snap (~8.5 cm).
    private let snapThresholdMeters: Float = 0.085
    /// Max Z difference allowed for magnetic edge snapping (~28 cm).
    private let snapMaxZDiffMeters: Float = 0.28
    /// Pull distance required to break a docked child free from its parent (~7.0 cm).
    private let undockBreakawayMeters: Float = 0.070

    private var nextZOrder: Int = 10

    // Active drag & resize snapshots
    private var dragStartPositions: [String: SIMD3<Float>] = [:]
    private var dragMovedClusterIds: Set<String> = []
    private var dragWasDockedChild: Bool = false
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
                isOpen: kind == .controls, // Start cleanly with Controls open
                isMinimized: false,
                pinMode: .floating,
                dockedTo: nil,
                zOrder: idx + 1
            )
        }
    }

    // MARK: - Window Queries & Lifecycle

    func window(id: String) -> SpatialWindow? {
        windows.first { $0.id == id }
    }

    func window(kind: SpatialWindowKind) -> SpatialWindow? {
        windows.first { $0.kind == kind }
    }

    var visibleWindows: [SpatialWindow] {
        windows.filter { $0.isVisibleInSpace }
    }

    var minimizedWindows: [SpatialWindow] {
        windows.filter { $0.isOpen && $0.isMinimized }
    }

    func setActiveMode(_ mode: SpatialViewMode) {
        guard activeMode != mode else { return }
        // Snapshot current mode's exact positions/scales/docks before switching
        var snapshot: [String: SpatialWindowPlacement] = [:]
        for win in windows {
            snapshot[win.id] = SpatialWindowPlacement(
                position: win.position,
                userScale: win.userScale,
                dockedTo: win.dockedTo
            )
        }
        savedModeLayouts[activeMode] = snapshot
        activeMode = mode

        // Restore the target mode's previously saved layout (or ergonomic wing defaults on first entry)
        if let restored = savedModeLayouts[mode] {
            for i in windows.indices {
                if let p = restored[windows[i].id] {
                    windows[i].position = p.position
                    windows[i].userScale = p.userScale
                    windows[i].dockedTo = p.dockedTo
                }
            }
        } else {
            for i in windows.indices {
                windows[i].position = windows[i].kind.defaultPosition
                windows[i].userScale = 1.0
                windows[i].dockedTo = nil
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
        if wasClosed && windows[idx].dockedTo == nil {
            windows[idx].position = kind.defaultPosition
        }
        recomputeDockedLayout()
    }

    func close(id: String) {
        guard let idx = index(of: id) else { return }
        let kind = windows[idx].kind
        windows[idx].isOpen = false
        windows[idx].isMinimized = false
        windows[idx].dockedTo = nil
        detachChildren(of: id)
        if activeSnapPreview?.sourceId == id || activeSnapPreview?.targetId == id {
            activeSnapPreview = nil
        }
        onWindowClosed?(kind)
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
    }

    func restore(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        recomputeDockedLayout()
    }

    func toggle(_ kind: SpatialWindowKind) {
        guard let win = window(kind: kind) else { return }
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
    }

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
            // Detach edge docks when pinning into HUD status bar or 3D world space
            windows[idx].dockedTo = nil
            detachChildren(of: id)
        }
        recomputeDockedLayout()
    }

    func focus(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].zOrder = bumpZ()
    }

    func resetLayout() {
        for i in windows.indices {
            windows[i].position = windows[i].kind.defaultPosition
            windows[i].userScale = 1.0
            windows[i].pinMode = .floating
            windows[i].dockedTo = nil
            windows[i].isMinimized = false
        }
        savedModeLayouts[activeMode] = nil
        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
    }

    // MARK: - 3D Grab & Edge-to-Edge Magnetic Snap / Dock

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

        // If this window is a cluster root (not docked to a parent), move all its docked descendants together.
        // If it IS docked to a parent, start with just itself so pulling away breaks it cleanly free!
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

        // If dragging a docked child, check breakaway distance; once broken free, include its own descendants.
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
                // Slight visual tug before breakaway (zero SwiftUI re-renders!)
                livePositions[id] = startPos + deltaWorkspace * 0.25
                return
            }
        }

        // Move dragged window (and its docked descendants) in full 3D space via non-published livePositions
        let proposedPos = startPos + deltaWorkspace
        livePositions[id] = proposedPos
        for cid in dragMovedClusterIds where cid != id {
            if let cStart = dragStartPositions[cid] {
                livePositions[cid] = cStart + deltaWorkspace
            }
        }

        // Check magnetic snap against all other visible windows outside our moved cluster
        let candidate = findBestSnapCandidate(for: id, proposedPos: proposedPos, excluding: dragMovedClusterIds)
        liveSnapPreview = candidate
        // Only publish to SwiftUI when snap target or edge actually changes (not every frame!)
        if activeSnapPreview?.targetId != candidate?.targetId || activeSnapPreview?.edge != candidate?.edge {
            activeSnapPreview = candidate
        }
    }

    func endDrag(id: String) {
        guard draggingWindowId == id else { return }
        // Commit livePositions into published `windows` once on gesture end
        for (cid, pos) in livePositions {
            if let cIdx = index(of: cid) {
                windows[cIdx].position = pos
            }
        }
        if let snap = liveSnapPreview, snap.sourceId == id, let idx = index(of: id) {
            let moveDelta = snap.snappedPosition - windows[idx].position
            windows[idx].position = snap.snappedPosition
            windows[idx].dockedTo = DockLink(
                targetId: snap.targetId,
                edge: snap.edge,
                alignOffset: snap.alignOffset
            )
            // Carry any children docked to `id` along with the snap delta
            for cid in dragMovedClusterIds where cid != id {
                if let cIdx = index(of: cid) {
                    windows[cIdx].position += moveDelta
                }
            }
            recomputeDockedLayout()
        }
        livePositions.removeAll()
        liveSnapPreview = nil
        draggingWindowId = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        dragStartPositions.removeAll()
        dragMovedClusterIds.removeAll()
        dragWasDockedChild = false
    }

    // MARK: - Corner Resize with Dynamic Proportional Content Scaling

    func beginResize(id: String) {
        guard let idx = index(of: id) else { return }
        focus(id: id)
        resizingWindowId = id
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
        // Bottom-right corner: +X widens, -Y heightens
        let startW = max(0.05, resizeStartHalfSize.x * 2.0)
        let startH = max(0.05, resizeStartHalfSize.y * 2.0)
        let ratioX = (startW + deltaWorkspace.x) / startW
        let ratioY = (startH - deltaWorkspace.y) / startH
        let factor = CGFloat(abs(deltaWorkspace.x) >= abs(deltaWorkspace.y) ? ratioX : ratioY)
        let nextScale = min(max(resizeStartScale * factor, SpatialWindow.minScale), SpatialWindow.maxScale)

        // Update non-published liveScales & livePositions at 90 Hz with ZERO SwiftUI re-renders!
        liveScales[id] = nextScale
        let win = windows[idx]
        let newHalfW = Float(win.baseSize.width * nextScale) / SpatialWindow.pointsPerMeter * 0.5
        let newHalfH = Float(win.totalBaseHeightPt * nextScale) / SpatialWindow.pointsPerMeter * 0.5
        let topLeftX = resizeStartPos.x - resizeStartHalfSize.x
        let topLeftY = resizeStartPos.y + resizeStartHalfSize.y
        livePositions[id] = SIMD3<Float>(
            topLeftX + newHalfW,
            topLeftY - newHalfH,
            resizeStartPos.z
        )
    }

    func endResize(id: String) {
        guard resizingWindowId == id else { return }
        if let idx = index(of: id) {
            if let s = liveScales[id] { windows[idx].userScale = s }
            if let p = livePositions[id] { windows[idx].position = p }
        }
        livePositions.removeAll()
        liveScales.removeAll()
        resizingWindowId = nil
        recomputeDockedLayout()
    }

    // MARK: - Magnetic Edge Snap Math & Docked Cluster Solver

    private func findBestSnapCandidate(
        for sourceId: String,
        proposedPos: SIMD3<Float>,
        excluding: Set<String>
    ) -> SnapCandidate? {
        guard let src = window(id: sourceId) else { return nil }
        var best: SnapCandidate? = nil
        var bestDist: Float = snapThresholdMeters

        for target in windows where target.isVisibleInSpace && target.pinMode == .floating && !excluding.contains(target.id) {
            if abs(proposedPos.z - target.position.z) > snapMaxZDiffMeters {
                continue
            }

            let sumHalfW = src.halfWidthMeters + target.halfWidthMeters + dockGapMeters
            let sumHalfH = src.halfHeightMeters + target.halfHeightMeters + dockGapMeters

            // 1. Right edge of target (source's Left touches target's Right)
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
                    edge: .right,
                    alignOffset: alignedY - target.position.y,
                    snappedPosition: SIMD3<Float>(rightX, alignedY, target.position.z),
                    highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                    highlightSize: SIMD3<Float>(0.008, max(0.08, seamH), 0.008)
                )
            }

            // 2. Left edge of target (source's Right touches target's Left)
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
                    edge: .left,
                    alignOffset: alignedY - target.position.y,
                    snappedPosition: SIMD3<Float>(leftX, alignedY, target.position.z),
                    highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                    highlightSize: SIMD3<Float>(0.008, max(0.08, seamH), 0.008)
                )
            }

            // 3. Top edge of target (source's Bottom touches target's Top)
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
                    edge: .top,
                    alignOffset: alignedX - target.position.x,
                    snappedPosition: SIMD3<Float>(alignedX, topY, target.position.z),
                    highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                    highlightSize: SIMD3<Float>(max(0.08, seamW), 0.008, 0.008)
                )
            }

            // 4. Bottom edge of target (source's Top touches target's Bottom)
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
                    edge: .bottom,
                    alignOffset: alignedX - target.position.x,
                    snappedPosition: SIMD3<Float>(alignedX, bottomY, target.position.z),
                    highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                    highlightSize: SIMD3<Float>(max(0.08, seamW), 0.008, 0.008)
                )
            }
        }

        return best
    }

    /// Magnetically snaps center-to-center, top-to-top (or left-to-left), or bottom-to-bottom (or right-to-right).
    private func alignCrossAxis(srcPos: Float, srcHalf: Float, dstPos: Float, dstHalf: Float) -> Float {
        let alignTol: Float = 0.055
        // Center alignment
        if abs(srcPos - dstPos) < alignTol {
            return dstPos
        }
        // High-edge alignment (top-to-top or right-to-right)
        let highAligned = (dstPos + dstHalf) - srcHalf
        if abs(srcPos - highAligned) < alignTol {
            return highAligned
        }
        // Low-edge alignment (bottom-to-bottom or left-to-left)
        let lowAligned = (dstPos - dstHalf) + srcHalf
        if abs(srcPos - lowAligned) < alignTol {
            return lowAligned
        }
        return srcPos
    }

    /// Solves positions for all docked child windows after any move or resize.
    private func recomputeDockedLayout() {
        // Iterate up to 4 passes to resolve chained docks (A -> B -> C)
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
