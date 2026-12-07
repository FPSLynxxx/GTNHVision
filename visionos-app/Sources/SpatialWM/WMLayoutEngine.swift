import Foundation
import CoreGraphics
import simd

/// Pure, stateless 3D geometry, orbital workspace, magnetic snapping, subtree movement,
/// docked overlap-avoidance, non-docked overlap repulsion, and auto-tidy engine.
/// Zero SwiftUI / RealityKit dependencies so every spatial invariant can be unit-tested directly.
enum WMLayoutEngine {

    // MARK: - Spatial Constants

    /// Cylindrical orbital shell radius around viewer's eyes (meters — Apple visionOS HIG comfortable 1.5–2.0m band).
    static let orbitRadiusMeters: Float = 1.60
    /// Comfortable primary horizontal Field-of-View half-angle for Auto-Tidy placement (~38°, avoids neck swivel).
    static let comfortableFovHalfAngleRad: Float = 0.66
    /// Subtle below-eye-level comfort offset (meters, Apple visionOS HIG ergonomics).
    static let comfortableEyeLevelYOffset: Float = -0.04
    /// Horizontal outset reserved on BOTH left & right edges for 3D corner resize arcs + hover halo (meters).
    static let chromeOutsetXMeters: Float = 0.026
    /// Bottom outset reserved below every floating window for the 3D grab bar & corner resize arcs (meters).
    static let chromeOutsetBottomMeters: Float = 0.036
    /// Horizontal gap between left/right docked windows (`>= 2 × chromeOutsetX + 1.6cm` so corner arcs NEVER collide).
    static let dockGapX: Float = 0.068
    /// Vertical gap between top/bottom docked windows (`>= chromeOutsetBottom + 3.6cm` so grab bar & arcs NEVER overlap below).
    static let dockGapY: Float = 0.074
    /// Magnetic edge-snap activation distance (meters).
    static let snapThresholdMeters: Float = 0.072
    /// Maximum radial Z delta allowed for magnetic snapping.
    static let snapMaxZDiffMeters: Float = 0.24
    /// Pull distance required to detach a docked child from its parent.
    static let undockBreakawayMeters: Float = 0.064
    /// Minimum edge-to-edge clearance between non-docked windows (guarantees handles never touch even after resizing).
    static let separationGapXMeters: Float = 0.068
    static let separationGapYMeters: Float = 0.074

    /// Centered ergonomic anchor inside the `1.64 × 1.08 × 1.00 m` TabletopVolume (zero clipping at 100%-125% UI scale).
    static let defaultTabletopAnchor = SIMD3<Float>(0, 0.04, -0.04)
    static let defaultImmersiveAnchor = SIMD3<Float>(0, -0.05, 1.48)
    /// Half-extents of `TabletopVolume` (`1.64 × 1.08 × 1.00 m`) for strict volume-safe window clamping.
    static let tabletopVolumeHalfExtents = SIMD3<Float>(0.82, 0.54, 0.50)

    // MARK: - Cylindrical Orbital Workspace Projection

    /// Projects workspace-local `(arcX, y, radialOffset)` onto the viewer-centered cylinder (`±140°` orbit).
    static func projectToOrbit(_ pos: SIMD3<Float>) -> (position: SIMD3<Float>, orientation: simd_quatf) {
        let r = orbitRadiusMeters
        let theta = min(max(pos.x / r, -2.45), 2.45)
        let radial = min(max(r - pos.z, 0.72), 2.35)
        let wx = radial * sin(theta)
        let wz = r - radial * cos(theta)
        let worldPos = SIMD3<Float>(wx, pos.y, wz)
        let rot = facingRotation(from: worldPos, toward: SIMD3<Float>(0, pos.y, r))
        return (worldPos, rot)
    }

    /// Inverse cylindrical projection from workspace 3D space back to `(arcX, y, radialOffset)`.
    static func unprojectFromOrbit(_ worldPos: SIMD3<Float>) -> SIMD3<Float> {
        let r = orbitRadiusMeters
        let vx = worldPos.x
        let vz = worldPos.z - r
        let rawTheta = (hypot(vx, vz) > 0.05) ? atan2(vx, -vz) : 0.0
        let theta = min(max(rawTheta, -2.40), 2.40)
        let radial = min(max(hypot(vx, vz), 0.78), 2.25)
        return SIMD3<Float>(theta * r, worldPos.y, r - radial)
    }

    /// Converts a raw 3D Cartesian hand translation inside `workspaceRoot` into an exact cylindrical
    /// `(dArcX, dY, dRadialOffset)` delta around the viewer's orbital ring so off-center card dragging
    /// tracks 1:1 along the curved cylinder without plunging radially toward/away from the viewer.
    static func orbitalDragDelta(startCylPos: SIMD3<Float>, worldDelta: SIMD3<Float>) -> SIMD3<Float> {
        let startWorld = projectToOrbit(startCylPos).position
        let targetCyl = unprojectFromOrbit(startWorld + worldDelta)
        return targetCyl - startCylPos
    }

    /// Projects a 3D Cartesian hand translation inside `workspaceRoot` onto a card's true 3D local
    /// tangent plane (`right`, `up`) so bottom-left / bottom-right corner resizing stays 100% linear
    /// and foreshortening-free at any orbital yaw angle (`±140°`).
    static func localPlaneResizeDelta(cardCylPos: SIMD3<Float>, worldDelta: SIMD3<Float>) -> SIMD2<Float> {
        let pose = projectToOrbit(cardCylPos)
        let rightAxis = pose.orientation.act(SIMD3<Float>(1, 0, 0))
        return SIMD2<Float>(simd_dot(worldDelta, rightAxis), worldDelta.y)
    }

    /// Exact Y-axis quaternion turning a panel's `+Z` front face straight toward `viewerPos`.
    static func facingRotation(from panelPos: SIMD3<Float>, toward viewerPos: SIMD3<Float>) -> simd_quatf {
        let dx = viewerPos.x - panelPos.x
        let dz = viewerPos.z - panelPos.z
        guard hypot(dx, dz) > 0.01 else {
            return simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        }
        return simd_quatf(angle: atan2(dx, dz), axis: SIMD3<Float>(0, 1, 0))
    }

    /// Computes a clamped orbital pose for dragging the entire workspace around `pivotPos`.
    static func orbitWorkspacePose(
        around pivotPos: SIMD3<Float>,
        proposedWorldPos: SIMD3<Float>,
        minRadius: Float = 0.95,
        maxRadius: Float = 2.55
    ) -> (position: SIMD3<Float>, orientation: simd_quatf) {
        let offset = proposedWorldPos - pivotPos
        var horiz = SIMD2<Float>(offset.x, offset.z)
        let len = simd_length(horiz)
        if len > 0.001 {
            let clampedR = min(max(len, minRadius), maxRadius)
            horiz *= (clampedR / len)
        } else {
            horiz = SIMD2<Float>(0, -1.42)
        }
        let clampedY = min(max(proposedWorldPos.y, pivotPos.y - 0.65), pivotPos.y + 0.65)
        let finalPos = SIMD3<Float>(pivotPos.x + horiz.x, clampedY, pivotPos.z + horiz.y)
        return (finalPos, facingRotation(from: finalPos, toward: pivotPos))
    }

    /// Computes a clamped Tabletop workspace pose facing the viewer seated at `(0, y, +1.15m)`.
    static func tabletopWorkspacePose(proposedPos: SIMD3<Float>) -> (position: SIMD3<Float>, orientation: simd_quatf) {
        let finalPos = SIMD3<Float>(
            min(max(proposedPos.x, -0.55), 0.55),
            min(max(proposedPos.y, -0.24), 0.32),
            min(max(proposedPos.z, -0.28), 0.34)
        )
        let viewerPos = SIMD3<Float>(0, finalPos.y, 1.15)
        return (finalPos, facingRotation(from: finalPos, toward: viewerPos))
    }

    // MARK: - Subtrees, Lock Groups & Cycle Sanitization

    /// Collects all window IDs that must move together when dragging `rootId`:
    /// 1) The entire docked descendant subtree of `rootId`, AND
    /// 2) Any visible floating windows sharing `rootId`'s non-nil `lockGroupId` (plus their docked subtrees).
    static func collectMoveCluster(rootId: String, in windows: [WMWindow]) -> Set<String> {
        let byId = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var cluster: Set<String> = [rootId]
        var frontier: [String] = [rootId]

        if let rootGroup = byId[rootId]?.lockGroupId {
            for w in windows where w.lockGroupId == rootGroup && w.isVisibleInSpace && w.presentation == .floating {
                if cluster.insert(w.id).inserted {
                    frontier.append(w.id)
                }
            }
        }

        while let current = frontier.popLast() {
            for w in windows where w.dock?.parentId == current {
                if cluster.insert(w.id).inserted {
                    frontier.append(w.id)
                }
            }
        }
        return cluster
    }

    /// Breaks any invalid, invisible-parent, or cyclic dock links so docked layout resolution always terminates.
    /// Clears `dock` on all nodes strictly ON a cycle while preserving non-cycle tail descendants.
    static func sanitizeDockGraph(_ windows: inout [WMWindow]) {
        let visibleFloatingIds = Set(
            windows.filter { $0.isVisibleInSpace && $0.presentation == .floating }.map { $0.id }
        )

        // Pass 1: Clear self-docks, non-floating children, and invisible/missing parents.
        for i in windows.indices {
            guard let dock = windows[i].dock else { continue }
            if dock.parentId == windows[i].id || !visibleFloatingIds.contains(dock.parentId) || windows[i].presentation != .floating {
                windows[i].dock = nil
            }
        }

        // Pass 2: Identify nodes strictly ON any cycle while preserving non-cycle tail descendants.
        let parentOf = Dictionary(
            windows.compactMap { w -> (String, String)? in
                guard let pid = w.dock?.parentId else { return nil }
                return (w.id, pid)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var cycleNodes: Set<String> = []
        var nonCycleNodes: Set<String> = []

        for startId in parentOf.keys {
            if cycleNodes.contains(startId) || nonCycleNodes.contains(startId) { continue }
            var path: [String] = []
            var indexInPath: [String: Int] = [:]
            var cur: String? = startId

            while let node = cur {
                if let cycleStart = indexInPath[node] {
                    for k in cycleStart..<path.count {
                        cycleNodes.insert(path[k])
                    }
                    break
                }
                if cycleNodes.contains(node) || nonCycleNodes.contains(node) {
                    break
                }
                indexInPath[node] = path.count
                path.append(node)
                cur = parentOf[node]
            }

            for node in path where !cycleNodes.contains(node) {
                nonCycleNodes.insert(node)
            }
        }

        for i in windows.indices where cycleNodes.contains(windows[i].id) {
            windows[i].dock = nil
        }
    }

    // MARK: - Arc Spacing & Clamping

    static func horizontalArcSpacing(halfW1: Float, halfW2: Float, radialOffset z: Float, gap: Float = dockGapX) -> Float {
        let radial = min(max(orbitRadiusMeters - z, 0.72), 2.35)
        let chord = max(0, halfW1 + halfW2 + gap)
        let ratio = min(chord / (2.0 * radial), 0.92)
        return 2.0 * orbitRadiusMeters * asin(ratio)
    }

    static func positionBounds(halfSize: SIMD2<Float>, mode: WMViewMode) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        switch mode {
        case .tabletop:
            let volHalf = tabletopVolumeHalfExtents
            let margin: Float = 0.015
            let anchor = defaultTabletopAnchor
            let maxWorldX = max(0.05, volHalf.x - margin - halfSize.x - chromeOutsetXMeters)
            let maxArc = orbitRadiusMeters * asin(min(maxWorldX / orbitRadiusMeters, 0.95))
            let rawMaxY = (volHalf.y - margin - halfSize.y) - anchor.y
            let rawMinY = (-volHalf.y + margin + halfSize.y + chromeOutsetBottomMeters) - anchor.y
            let minY = min(rawMinY, rawMaxY)
            let maxY = max(rawMinY, rawMaxY)
            return (
                min: SIMD3<Float>(-maxArc, minY, -0.26),
                max: SIMD3<Float>(maxArc, maxY, 0.26)
            )
        case .immersive:
            let maxArc: Float = orbitRadiusMeters * 2.35
            return (
                min: SIMD3<Float>(-maxArc, -0.85, -0.75),
                max: SIMD3<Float>(maxArc, 0.95, 0.72)
            )
        }
    }

    static func clampPosition(_ pos: SIMD3<Float>, halfSize: SIMD2<Float>, mode: WMViewMode) -> SIMD3<Float> {
        let b = positionBounds(halfSize: halfSize, mode: mode)
        return SIMD3<Float>(
            min(max(pos.x, b.min.x), b.max.x),
            min(max(pos.y, b.min.y), b.max.y),
            min(max(pos.z, b.min.z), b.max.z)
        )
    }

    // MARK: - Overlap Detection & Docked Slot Calculation

    struct PanelBox {
        let id: String
        let center: SIMD3<Float>
        let halfW: Float
        let halfH: Float
    }

    /// Accounts for external 3D chrome handles (bottom grab bar + dual corner resize arcs) in overlap checks
    /// so neighboring resize arcs & glass edges can NEVER overlap, even after resizing.
    static func boxesOverlap(_ a: PanelBox, _ b: PanelBox, marginX: Float = separationGapXMeters * 0.85, marginY: Float = separationGapYMeters * 0.85) -> Bool {
        if abs(a.center.z - b.center.z) > 0.22 { return false }
        let dx = abs(a.center.x - b.center.x)
        let dy = abs(a.center.y - b.center.y)
        let avgZ = (a.center.z + b.center.z) * 0.5
        let reqX = horizontalArcSpacing(halfW1: a.halfW, halfW2: b.halfW, radialOffset: avgZ, gap: marginX)
        return dx < reqX && dy < (a.halfH + b.halfH + marginY)
    }

    static func dockedPosition(
        childHalf: SIMD2<Float>,
        parentPos: SIMD3<Float>,
        parentHalf: SIMD2<Float>,
        edge: WMDockEdge,
        slideOffset: Float
    ) -> SIMD3<Float> {
        switch edge {
        case .right:
            let dx = horizontalArcSpacing(halfW1: parentHalf.x, halfW2: childHalf.x, radialOffset: parentPos.z)
            return SIMD3<Float>(parentPos.x + dx, parentPos.y + slideOffset, parentPos.z)
        case .left:
            let dx = horizontalArcSpacing(halfW1: parentHalf.x, halfW2: childHalf.x, radialOffset: parentPos.z)
            return SIMD3<Float>(parentPos.x - dx, parentPos.y + slideOffset, parentPos.z)
        case .top:
            let dy = parentHalf.y + childHalf.y + dockGapY
            return SIMD3<Float>(parentPos.x + slideOffset, parentPos.y + dy, parentPos.z)
        case .bottom:
            let dy = parentHalf.y + childHalf.y + dockGapY
            return SIMD3<Float>(parentPos.x + slideOffset, parentPos.y - dy, parentPos.z)
        }
    }

    /// Finds the nearest collision-free `slideOffset` along a docked edge so docked windows NEVER overlap
    /// other docked siblings or unrelated floating panels.
    static func overlapFreeSlideOffset(
        childId: String,
        childHalf: SIMD2<Float>,
        parentPos: SIMD3<Float>,
        parentHalf: SIMD2<Float>,
        edge: WMDockEdge,
        desiredSlide: Float,
        occupied: [PanelBox]
    ) -> (slideOffset: Float, position: SIMD3<Float>, wasAdjusted: Bool) {
        let desiredPos = dockedPosition(
            childHalf: childHalf,
            parentPos: parentPos,
            parentHalf: parentHalf,
            edge: edge,
            slideOffset: desiredSlide
        )
        let testBox = PanelBox(id: childId, center: desiredPos, halfW: childHalf.x, halfH: childHalf.y)
        if !occupied.contains(where: { $0.id != childId && boxesOverlap(testBox, $0) }) {
            return (desiredSlide, desiredPos, false)
        }

        // Search alternating positive/negative offsets along the seam axis for the closest non-overlapping slot.
        let step: Float = edge.isHorizontalNeighbor
            ? max(0.06, childHalf.y * 0.55)
            : max(0.06, childHalf.x * 0.55)

        for k in 1...18 {
            let delta = Float(k) * step
            for sign: Float in [1.0, -1.0] {
                let candidateSlide = desiredSlide + sign * delta
                let candidatePos = dockedPosition(
                    childHalf: childHalf,
                    parentPos: parentPos,
                    parentHalf: parentHalf,
                    edge: edge,
                    slideOffset: candidateSlide
                )
                let box = PanelBox(id: childId, center: candidatePos, halfW: childHalf.x, halfH: childHalf.y)
                if !occupied.contains(where: { $0.id != childId && boxesOverlap(box, $0) }) {
                    return (candidateSlide, candidatePos, true)
                }
            }
        }
        return (desiredSlide, desiredPos, false)
    }

    // MARK: - Magnetic Edge Snapping with Adjustment

    static func findSnapCandidate(
        sourceId: String,
        proposedPos: SIMD3<Float>,
        windows: [WMWindow],
        movingClusterIds: Set<String>,
        globalScale: CGFloat,
        livePositions: [String: SIMD3<Float>] = [:],
        liveScales: [String: CGFloat] = [:],
        liveSizesPt: [String: CGSize] = [:]
    ) -> WMSnapCandidate? {
        guard let src = windows.first(where: { $0.id == sourceId }),
              src.presentation == .floating else { return nil }

        let srcHalf = src.halfSizeMeters(
            globalScale: globalScale,
            scaleOverride: liveScales[sourceId],
            sizeOverridePt: liveSizesPt[sourceId]
        )
        let occupied: [PanelBox] = windows.compactMap { w in
            guard w.isVisibleInSpace, w.presentation == .floating, !movingClusterIds.contains(w.id) else { return nil }
            let p = livePositions[w.id] ?? w.position
            let h = w.halfSizeMeters(
                globalScale: globalScale,
                scaleOverride: liveScales[w.id],
                sizeOverridePt: liveSizesPt[w.id]
            )
            return PanelBox(id: w.id, center: p, halfW: h.x, halfH: h.y)
        }

        var best: WMSnapCandidate? = nil
        var bestDist = snapThresholdMeters

        for dst in windows where dst.isVisibleInSpace && dst.presentation == .floating && !movingClusterIds.contains(dst.id) {
            let dstPos = livePositions[dst.id] ?? dst.position
            guard abs(proposedPos.z - dstPos.z) <= snapMaxZDiffMeters else { continue }
            let dstHalf = dst.halfSizeMeters(
                globalScale: globalScale,
                scaleOverride: liveScales[dst.id],
                sizeOverridePt: liveSizesPt[dst.id]
            )

            for edge in WMDockEdge.allCases {
                let edgeDist: Float
                let crossOverlap: Bool
                let rawSlide: Float

                switch edge {
                case .right:
                    let expectedX = dstPos.x + horizontalArcSpacing(halfW1: dstHalf.x, halfW2: srcHalf.x, radialOffset: dstPos.z)
                    edgeDist = abs(proposedPos.x - expectedX)
                    crossOverlap = abs(proposedPos.y - dstPos.y) < (dstHalf.y + srcHalf.y + 0.08)
                    rawSlide = snappedAlignmentOffset(
                        srcPos: proposedPos.y, srcHalf: srcHalf.y,
                        dstPos: dstPos.y, dstHalf: dstHalf.y
                    )
                case .left:
                    let expectedX = dstPos.x - horizontalArcSpacing(halfW1: dstHalf.x, halfW2: srcHalf.x, radialOffset: dstPos.z)
                    edgeDist = abs(proposedPos.x - expectedX)
                    crossOverlap = abs(proposedPos.y - dstPos.y) < (dstHalf.y + srcHalf.y + 0.08)
                    rawSlide = snappedAlignmentOffset(
                        srcPos: proposedPos.y, srcHalf: srcHalf.y,
                        dstPos: dstPos.y, dstHalf: dstHalf.y
                    )
                case .top:
                    let expectedY = dstPos.y + dstHalf.y + srcHalf.y + dockGapY
                    edgeDist = abs(proposedPos.y - expectedY)
                    crossOverlap = abs(proposedPos.x - dstPos.x) < (dstHalf.x + srcHalf.x + 0.08)
                    rawSlide = snappedAlignmentOffset(
                        srcPos: proposedPos.x, srcHalf: srcHalf.x,
                        dstPos: dstPos.x, dstHalf: dstHalf.x
                    )
                case .bottom:
                    let expectedY = dstPos.y - dstHalf.y - srcHalf.y - dockGapY
                    edgeDist = abs(proposedPos.y - expectedY)
                    crossOverlap = abs(proposedPos.x - dstPos.x) < (dstHalf.x + srcHalf.x + 0.08)
                    rawSlide = snappedAlignmentOffset(
                        srcPos: proposedPos.x, srcHalf: srcHalf.x,
                        dstPos: dstPos.x, dstHalf: dstHalf.x
                    )
                }

                guard crossOverlap && edgeDist < bestDist else { continue }

                let solved = overlapFreeSlideOffset(
                    childId: sourceId,
                    childHalf: srcHalf,
                    parentPos: dstPos,
                    parentHalf: dstHalf,
                    edge: edge,
                    desiredSlide: rawSlide,
                    occupied: occupied
                )

                let seamCenter: SIMD3<Float>
                let seamSize: SIMD3<Float>
                switch edge {
                case .right:
                    seamCenter = SIMD3<Float>(dstPos.x + dstHalf.x + dockGapX * 0.5, solved.position.y, dstPos.z)
                    seamSize = SIMD3<Float>(0.008, min(dstHalf.y, srcHalf.y) * 1.85, 0.008)
                case .left:
                    seamCenter = SIMD3<Float>(dstPos.x - dstHalf.x - dockGapX * 0.5, solved.position.y, dstPos.z)
                    seamSize = SIMD3<Float>(0.008, min(dstHalf.y, srcHalf.y) * 1.85, 0.008)
                case .top:
                    seamCenter = SIMD3<Float>(solved.position.x, dstPos.y + dstHalf.y + dockGapY * 0.5, dstPos.z)
                    seamSize = SIMD3<Float>(min(dstHalf.x, srcHalf.x) * 1.85, 0.008, 0.008)
                case .bottom:
                    seamCenter = SIMD3<Float>(solved.position.x, dstPos.y - dstHalf.y - dockGapY * 0.5, dstPos.z)
                    seamSize = SIMD3<Float>(min(dstHalf.x, srcHalf.x) * 1.85, 0.008, 0.008)
                }

                bestDist = edgeDist
                best = WMSnapCandidate(
                    sourceId: sourceId,
                    targetId: dst.id,
                    edge: edge,
                    slideOffset: solved.slideOffset,
                    snappedPosition: solved.position,
                    seamCenter: seamCenter,
                    seamSize: seamSize,
                    ghostSize: SIMD2<Float>(srcHalf.x * 2.0, srcHalf.y * 2.0),
                    adjustedForOverlap: solved.wasAdjusted
                )
            }
        }

        return best
    }

    /// Snaps cross-axis slide offset cleanly to center, top/left flush, or bottom/right flush when close,
    /// while preserving smooth continuous manual adjustment otherwise.
    private static func snappedAlignmentOffset(srcPos: Float, srcHalf: Float, dstPos: Float, dstHalf: Float) -> Float {
        let raw = srcPos - dstPos
        let flushHigh = dstHalf - srcHalf
        let flushLow = -dstHalf + srcHalf
        let snapTol: Float = 0.032

        if abs(raw) < snapTol { return 0 }
        if abs(raw - flushHigh) < snapTol { return flushHigh }
        if abs(raw - flushLow) < snapTol { return flushLow }
        return raw
    }

    // MARK: - Topologically Resolve All Docked Trees (Avoid Overlap While Docked)

    /// Recomputes every docked child's exact position from its parent, guaranteeing zero overlap among docked windows.
    static func resolveDockedLayout(
        _ windows: inout [WMWindow],
        globalScale: CGFloat,
        clampMode: WMViewMode? = nil,
        liveSizesPt: [String: CGSize] = [:]
    ) {
        sanitizeDockGraph(&windows)

        // Build depth order (roots first, then children) so parents are always placed before children.
        let indexById = Dictionary(windows.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        func depth(of idx: Int) -> Int {
            var d = 0
            var cur = windows[idx].dock?.parentId
            while let pid = cur, let pIdx = indexById[pid], d < windows.count {
                d += 1
                cur = windows[pIdx].dock?.parentId
            }
            return d
        }

        let orderedIndices = windows.indices.sorted { depth(of: $0) < depth(of: $1) }
        var placed: [PanelBox] = []

        for idx in orderedIndices {
            let win = windows[idx]
            guard win.isVisibleInSpace, win.presentation == .floating else { continue }
            let half = win.halfSizeMeters(globalScale: globalScale, sizeOverridePt: liveSizesPt[win.id])

            if var dock = win.dock, let pIdx = indexById[dock.parentId] {
                let parent = windows[pIdx]
                let pHalf = parent.halfSizeMeters(globalScale: globalScale, sizeOverridePt: liveSizesPt[parent.id])
                let solved = overlapFreeSlideOffset(
                    childId: win.id,
                    childHalf: half,
                    parentPos: parent.position,
                    parentHalf: pHalf,
                    edge: dock.edge,
                    desiredSlide: dock.slideOffset,
                    occupied: placed
                )
                dock.slideOffset = solved.slideOffset
                windows[idx].dock = dock
                // Keep docked children strictly flush to their parent's seam (never individually clamp onto parent!)
                windows[idx].position = solved.position
            }
            placed.append(PanelBox(id: win.id, center: windows[idx].position, halfW: half.x, halfH: half.y))
        }

        // Rigidly clamp each unlocked docked tree into `clampMode` bounds without compressing docked seams.
        if let mode = clampMode {
            var childrenByParent: [String: [Int]] = [:]
            for i in windows.indices {
                let w = windows[i]
                guard w.isVisibleInSpace, w.presentation == .floating, let pid = w.dock?.parentId else { continue }
                childrenByParent[pid, default: []].append(i)
            }

            for rootIdx in windows.indices {
                let root = windows[rootIdx]
                guard root.isVisibleInSpace, root.presentation == .floating, root.dock == nil else { continue }

                var treeIndices: [Int] = [rootIdx]
                var frontier: [String] = [root.id]
                var seen: Set<String> = [root.id]
                while let cur = frontier.popLast() {
                    for childIdx in childrenByParent[cur] ?? [] {
                        let cid = windows[childIdx].id
                        if seen.insert(cid).inserted {
                            treeIndices.append(childIdx)
                            frontier.append(cid)
                        }
                    }
                }

                // Skip locked trees so pinned windows remain immovable anchors.
                if treeIndices.contains(where: { windows[$0].isPositionLocked }) {
                    continue
                }

                var lo = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
                var hi = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
                for idx in treeIndices {
                    let half = windows[idx].halfSizeMeters(globalScale: globalScale, sizeOverridePt: liveSizesPt[windows[idx].id])
                    let b = positionBounds(halfSize: half, mode: mode)
                    let pos = windows[idx].position
                    lo = simd_max(lo, b.min - pos)
                    hi = simd_min(hi, b.max - pos)
                }

                let shiftX: Float = (lo.x <= hi.x) ? min(max(0, lo.x), hi.x) : (lo.x + hi.x) * 0.5
                let shiftY: Float = (lo.y <= hi.y) ? min(max(0, lo.y), hi.y) : (lo.y + hi.y) * 0.5
                let shiftZ: Float = (lo.z <= hi.z) ? min(max(0, lo.z), hi.z) : (lo.z + hi.z) * 0.5
                let shift = SIMD3<Float>(shiftX, shiftY, shiftZ)

                if simd_length(shift) > 0.0001 {
                    for idx in treeIndices {
                        windows[idx].position += shift
                    }
                }
            }
        }
    }

    // MARK: - Non-Docked Overlap Repulsion (Full Chrome-Clearance Pairwise Guarantee)

    /// Returns true if any visible floating window extends beyond Apple HIG's comfortable `±38°` primary FoV (#6).
    static func exceedsComfortableFov(windows: [WMWindow], globalScale: CGFloat) -> Bool {
        let maxArc = orbitRadiusMeters * comfortableFovHalfAngleRad
        for w in windows where w.isVisibleInSpace && w.presentation == .floating {
            let hw = w.halfSizeMeters(globalScale: globalScale).x
            let halfArc = horizontalArcSpacing(halfW1: hw, halfW2: 0, radialOffset: w.position.z, gap: 0)
            if abs(w.position.x) + halfArc > maxArc + 0.08 {
                return true
            }
        }
        return false
    }

    /// Iteratively separates ALL overlapping floating window clusters (including after an in-place 3D resize
    /// or global UI scale increase!) using size-aware cylindrical arc spacing and chrome-handle clearance.
    /// Windows with `isPositionLocked == true` act as immovable anchors so other windows glide around them (#7).
    static func resolveNonDockedOverlaps(
        movingClusterIds: Set<String>,
        windows: inout [WMWindow],
        globalScale: CGFloat,
        mode: WMViewMode
    ) {
        let maxIterations = 14
        for _ in 0..<maxIterations {
            var movedAny = false

            let visibleRoots = windows.filter {
                $0.isVisibleInSpace && $0.presentation == .floating && $0.dock == nil
            }
            let orderedRoots = visibleRoots.sorted { a, b in
                let aMoving = movingClusterIds.contains(a.id)
                let bMoving = movingClusterIds.contains(b.id)
                if aMoving != bMoving { return aMoving }
                return a.zOrder < b.zOrder
            }

            for root in orderedRoots {
                let clusterA = collectMoveCluster(rootId: root.id, in: windows)
                // Respect per-window Position Lock (#7): immovable clusters never get nudged by neighbors.
                let clusterIsLocked = windows.contains { clusterA.contains($0.id) && $0.isPositionLocked }
                if clusterIsLocked { continue }

                var push = SIMD3<Float>.zero

                for winA in windows where clusterA.contains(winA.id) && winA.isVisibleInSpace && winA.presentation == .floating {
                    let hA = winA.halfSizeMeters(globalScale: globalScale)
                    for other in windows where !clusterA.contains(other.id)
                        && other.isVisibleInSpace
                        && other.presentation == .floating {
                        if abs(winA.position.z - other.position.z) > 0.22 { continue }
                        let hB = other.halfSizeMeters(globalScale: globalScale)
                        let dx = winA.position.x - other.position.x
                        let dy = winA.position.y - other.position.y
                        // Size-aware cylindrical chord arc spacing so large scaled windows never clip neighbors!
                        let avgZ = (winA.position.z + other.position.z) * 0.5
                        let reqX = horizontalArcSpacing(halfW1: hA.x, halfW2: hB.x, radialOffset: avgZ, gap: separationGapXMeters)
                        let reqY = hA.y + hB.y + separationGapYMeters
                        let penX = reqX - abs(dx)
                        let penY = reqY - abs(dy)
                        guard penX > 0 && penY > 0 else { continue }

                        // Prefer sliding horizontally along the comfortable orbital ring unless stacked vertically!
                        if penX * 0.65 <= penY {
                            let dir: Float = dx >= 0 ? 1 : -1
                            push.x += dir * (penX + 0.008)
                        } else {
                            let dir: Float = dy >= 0 ? 1 : -1
                            push.y += dir * (penY + 0.008)
                        }
                    }
                }

                if simd_length(push) > 0.0005, let rootIdx = windows.firstIndex(where: { $0.id == root.id }) {
                    let rootHalf = windows[rootIdx].halfSizeMeters(globalScale: globalScale)
                    let clampedRoot = clampPosition(windows[rootIdx].position + push, halfSize: rootHalf, mode: mode)
                    let applied = clampedRoot - windows[rootIdx].position
                    if simd_length(applied) > 0.0005 {
                        for j in windows.indices where clusterA.contains(windows[j].id) {
                            windows[j].position += applied
                        }
                        movedAny = true
                    }
                }
            }

            if !movedAny { break }
        }
        resolveDockedLayout(&windows, globalScale: globalScale, clampMode: mode)
    }

    // MARK: - Auto-Tidy Arc / Stacking / Row / Grid

    /// Arranges all visible floating windows according to `style`, breaking stale dock links cleanly.
    static func applyAutoTidy(
        style: WMArrangeStyle,
        windows: inout [WMWindow],
        globalScale: CGFloat,
        mode: WMViewMode
    ) {
        let targetIndices = windows.indices
            .filter { windows[$0].isVisibleInSpace && windows[$0].presentation == .floating && !windows[$0].isPositionLocked }
            .sorted { windows[$0].zOrder < windows[$1].zOrder }
        guard !targetIndices.isEmpty else { return }

        let movedIds = Set(targetIndices.map { windows[$0].id })
        for idx in targetIndices {
            windows[idx].dock = nil
        }
        // Detach any position-locked child whose parent is being repositioned by tidy.
        for i in windows.indices where windows[i].isPositionLocked {
            if let pid = windows[i].dock?.parentId, movedIds.contains(pid) {
                windows[i].dock = nil
            }
        }

        let gapX: Float = dockGapX
        let gapY: Float = dockGapY

        switch style {
        case .curvedArc, .horizontalRow:
            let zDepth: Float = (style == .curvedArc) ? 0.0 : 0.06
            let widths = targetIndices.map { windows[$0].widthMeters(globalScale: globalScale) }
            var arcWidths: [Float] = widths
            if style == .curvedArc {
                arcWidths = targetIndices.map { idx in
                    let hw = windows[idx].widthMeters(globalScale: globalScale) * 0.5
                    return horizontalArcSpacing(halfW1: hw, halfW2: 0, radialOffset: zDepth, gap: 0) * 2.0
                }
            }
            let totalSpan = arcWidths.reduce(0, +) + Float(max(0, targetIndices.count - 1)) * gapX
            // Apple visionOS HIG Field of View: keep Auto-Tidy within comfortable primary FoV (±38°),
            // wrapping excess windows cleanly to a second subtle row instead of pushing them behind the user's neck.
            let maxComfortableSpan = orbitRadiusMeters * comfortableFovHalfAngleRad * 2.0
            let useTwoRows = (style == .curvedArc) && (totalSpan > maxComfortableSpan) && targetIndices.count >= 3
            if useTwoRows {
                let split = (targetIndices.count + 1) / 2
                let topRow = Array(targetIndices.prefix(split))
                let botRow = Array(targetIndices.dropFirst(split))
                let topMaxH = topRow.map { windows[$0].heightMeters(globalScale: globalScale) }.max() ?? 0.30
                let botMaxH = botRow.map { windows[$0].heightMeters(globalScale: globalScale) }.max() ?? 0.30
                let rowShift = (topMaxH + botMaxH) * 0.25 + gapY * 0.5
                let rows: [([Int], Float)] = [
                    (topRow, comfortableEyeLevelYOffset + rowShift),
                    (botRow, comfortableEyeLevelYOffset - rowShift)
                ]
                for (rowIndices, rowY) in rows {
                    let spans = rowIndices.map { idx -> Float in
                        let hw = windows[idx].widthMeters(globalScale: globalScale) * 0.5
                        return horizontalArcSpacing(halfW1: hw, halfW2: 0, radialOffset: zDepth, gap: 0) * 2.0
                    }
                    let rowTotal = spans.reduce(0, +) + Float(max(0, rowIndices.count - 1)) * gapX
                    var cursor = -rowTotal * 0.5
                    for (pos, idx) in rowIndices.enumerated() {
                        let span = spans[pos]
                        let cx = cursor + span * 0.5
                        let half = windows[idx].halfSizeMeters(globalScale: globalScale)
                        windows[idx].position = clampPosition(SIMD3<Float>(cx, rowY, zDepth), halfSize: half, mode: mode)
                        cursor += span + gapX
                    }
                }
            } else {
                var cursor = -totalSpan * 0.5
                for (pos, idx) in targetIndices.enumerated() {
                    let span = arcWidths[pos]
                    let cx = cursor + span * 0.5
                    let half = windows[idx].halfSizeMeters(globalScale: globalScale)
                    windows[idx].position = clampPosition(SIMD3<Float>(cx, comfortableEyeLevelYOffset + 0.06, zDepth), halfSize: half, mode: mode)
                    cursor += span + gapX
                }
            }

        case .verticalStack:
            let heights = targetIndices.map { windows[$0].heightMeters(globalScale: globalScale) }
            let totalH = heights.reduce(0, +) + Float(max(0, targetIndices.count - 1)) * gapY
            var cursorY = totalH * 0.5
            for (pos, idx) in targetIndices.enumerated() {
                let h = heights[pos]
                let cy = cursorY - h * 0.5
                let half = windows[idx].halfSizeMeters(globalScale: globalScale)
                windows[idx].position = clampPosition(SIMD3<Float>(0, cy, 0), halfSize: half, mode: mode)
                cursorY -= (h + gapY)
            }

        case .grid:
            let cols = max(1, Int(ceil(sqrt(Double(targetIndices.count)))))
            let rows = Int(ceil(Double(targetIndices.count) / Double(cols)))
            let maxW = targetIndices.map { windows[$0].widthMeters(globalScale: globalScale) }.max() ?? 0.36
            let maxH = targetIndices.map { windows[$0].heightMeters(globalScale: globalScale) }.max() ?? 0.30
            let cellW = maxW + gapX
            let cellH = maxH + gapY
            let totalW = Float(cols - 1) * cellW
            let totalH = Float(rows - 1) * cellH

            for (i, idx) in targetIndices.enumerated() {
                let r = i / cols
                let c = i % cols
                let x = -totalW * 0.5 + Float(c) * cellW
                let y = totalH * 0.5 - Float(r) * cellH + 0.06
                let half = windows[idx].halfSizeMeters(globalScale: globalScale)
                windows[idx].position = clampPosition(SIMD3<Float>(x, y, 0), halfSize: half, mode: mode)
            }
        }

        if windows.contains(where: { $0.isVisibleInSpace && $0.presentation == .floating && $0.isPositionLocked }) {
            resolveNonDockedOverlaps(
                movingClusterIds: movedIds,
                windows: &windows,
                globalScale: globalScale,
                mode: mode
            )
        }
    }
}
