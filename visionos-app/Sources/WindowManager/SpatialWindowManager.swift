import Foundation
import CoreGraphics
import simd

/// Detached 3D Spatial Window Manager owning all in-app HUD/GUI/UI panels,
/// designed VR-first to Apple visionOS HIG ergonomics.
@MainActor
final class SpatialWindowManager: ObservableObject {
    @Published var windows: [SpatialWindow] = []
    @Published var activeSnapPreview: SnapCandidate? = nil
    @Published var draggingWindowId: String? = nil
    @Published var resizingWindowId: String? = nil
    /// Global readability multiplier controlled by the `− / +` buttons on the Spatial Dock toolbar (`0.75x`–`1.60x`).
    @Published var globalUIScale: CGFloat = 1.0
    /// Temporarily hides ALL floating windows, HUD strips, and locked/pinned cards while keeping the taskbar visible.
    @Published var areAllElementsHidden: Bool = false
    /// User-saved custom named HUD/UI workspace layouts (persisted across restarts).
    @Published var savedLayouts: [SavedSpatialLayout] = []

    /// Monotonically incremented only when window structure/placement actually changes,
    /// allowing `SpatialWindowRig.sync(...)` to run in 0.00 ms when the user simply pans/rotates the world.
    private(set) var layoutVersion: Int = 1

    /// Non-published live drag/resize transforms mutated at 90 Hz directly onto RealityKit entities
    /// without firing SwiftUI `objectWillChange` re-renders! Committed into `windows` on gesture end.
    var livePositions: [String: SIMD3<Float>] = [:]
    var liveScales: [String: CGFloat] = [:]
    var liveSnapPreview: SnapCandidate? = nil

    /// Callback fired when a specific window is closed (e.g. main WAILA Inspector sends `{"cancel":true}`).
    var onWindowClosed: ((SpatialWindowKind) -> Void)?
    /// Callback fired when the user taps the Recenter UI button on the Dock Pill (1:1 Space).
    var onRecenterWorkspace: (() -> Void)?
    /// Callback fired when a mode's workspace root anchor changes (e.g. loading a saved layout or resetting workspace).
    var onWorkspaceAnchorChanged: ((SpatialViewMode, SIMD3<Float>) -> Void)?

    @Published private(set) var activeMode: SpatialViewMode = .tabletop
    private var savedModeLayouts: [SpatialViewMode: [String: SpatialWindowPlacement]] = [:]
    private var savedModeGlobalScales: [SpatialViewMode: CGFloat] = [:]
    private var savedWorkspaceAnchors: [SpatialViewMode: SIMD3<Float>] = [:]
    private static let persistenceKey = "gtnhvision.spatialLayouts.v3"
    private static let lockedPersistenceKey = "gtnhvision.lockedElements.v1"
    private static let poppedDashboardsPersistenceKey = "gtnhvision.poppedDashboards.v1"
    private static let namedLayoutsPersistenceKey = "gtnhvision.namedLayouts.v1"
    private static let globalScaleKey = "gtnhvision.globalUIScale.v1"
    private static let modeGlobalScaleKey = "gtnhvision.modeGlobalUIScale.v1"
    private static let modeWorkspaceAnchorKey = "gtnhvision.modeWorkspaceAnchor.v4"
    private static let legacyModeWorkspaceAnchorKey = "gtnhvision.modeWorkspaceAnchor.v3"

    /// Default Tabletop workspace root positioned cleanly BEHIND (`-Z`) and ABOVE (`+Y`) the close-low Tabletop
    /// so all floating UIs and the Interaction Pill stay in comfortable forward sightlines (never below/behind the user)!
    static let defaultTabletopWorkspaceAnchor = SIMD3<Float>(0, 0.24, -0.26)
    /// Default Immersive workspace root offset relative to head gaze `(right, up, forwardMeters)`.
    static let defaultImmersiveWorkspaceAnchor = SIMD3<Float>(0, -0.05, 1.48)

    /// Horizontal gap between left/right docked windows (~3.6 cm: cleanly clears bottom-right resize arc & glass bevel).
    private let dockGapX: Float = 0.036
    /// Vertical gap between top/bottom docked windows (~5.6 cm: cleanly clears slim bottom window grab bar + resize arc).
    private let dockGapY: Float = 0.056
    /// Calm magnetic edge-snap radius (~6.2 cm) so nearby windows don't snap unexpectedly.
    private let snapThresholdMeters: Float = 0.062
    /// Intentional center-drop Tab Merge radius (~7.8 cm).
    private let tabMergeRadiusMeters: Float = 0.078
    /// Max Z difference allowed for magnetic edge snapping (~24 cm).
    private let snapMaxZDiffMeters: Float = 0.24
    /// Pull distance required to break a docked child free from its parent (~6.0 cm).
    private let undockBreakawayMeters: Float = 0.060

    private var nextZOrder: Int = 10
    private var duplicateCounter: Int = 0
    private var liveRefreshCursor: Int = 0
    private let ephemeral: Bool
    /// Unscaled baseline positions for floating root windows so repeated Tabletop zoom in/out never ratchets inward.
    private var unscaledRootPositions: [String: SIMD3<Float>] = [:]

    // Active drag & resize snapshots
    private var dragStartPositions: [String: SIMD3<Float>] = [:]
    private var dragStartWorldPos: SIMD3<Float> = .zero
    private var dragMovedClusterIds: Set<String> = []
    private var dragWasDockedChild: Bool = false
    private var resizeCorner: ResizeCorner = .bottomRight
    private var resizeStartScale: CGFloat = 1.0
    private var resizeStartPos: SIMD3<Float> = .zero
    private var resizeStartHalfSize: SIMD2<Float> = .zero

    init(ephemeral: Bool = false) {
        self.ephemeral = ephemeral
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
        if !ephemeral {
            loadPersistedLayouts()
            loadPersistedModeGlobalScales()
            loadPersistedWorkspaceAnchors()
            loadPersistedLockedElements()
            loadPersistedPoppedDashboards()
            loadNamedLayouts()
            globalUIScale = savedModeGlobalScales[.tabletop] ?? 1.0
            applySavedLayoutIfPresent(for: .tabletop)
        }
        recomputeDockedLayout()
        captureUnscaledRootPositions()
    }

    // MARK: - Per-Mode Workspace Anchors (Tabletop Volume Position vs. 1:1 Head-Relative Offset)

    func defaultWorkspaceAnchor(for mode: SpatialViewMode) -> SIMD3<Float> {
        mode == .tabletop ? Self.defaultTabletopWorkspaceAnchor : Self.defaultImmersiveWorkspaceAnchor
    }

    func workspaceAnchor(for mode: SpatialViewMode) -> SIMD3<Float> {
        savedWorkspaceAnchors[mode] ?? defaultWorkspaceAnchor(for: mode)
    }

    func setWorkspaceAnchor(_ anchor: SIMD3<Float>, for mode: SpatialViewMode, notify: Bool = false) {
        savedWorkspaceAnchors[mode] = anchor
        persistWorkspaceAnchors()
        if notify {
            onWorkspaceAnchorChanged?(mode, anchor)
        }
    }

    func resetWorkspaceAnchor(for mode: SpatialViewMode) {
        let def = defaultWorkspaceAnchor(for: mode)
        setWorkspaceAnchor(def, for: mode, notify: true)
    }

    // MARK: - Global UI Scale (Zoom-Aware Snap Repositioning) & Custom Renaming

    func adjustGlobalScale(delta: CGFloat) {
        let oldScale = globalUIScale
        let next = (globalUIScale + delta).roundedToStep(0.05)
        let clamped = min(max(next, 0.75), 1.60)
        guard abs(clamped - oldScale) > 0.001 else { return }
        applyGlobalScaleChange(from: oldScale, to: clamped)
    }

    func resetGlobalScale() {
        let oldScale = globalUIScale
        guard abs(1.0 - oldScale) > 0.001 else { return }
        applyGlobalScaleChange(from: oldScale, to: 1.0)
    }

    /// Scales floating window spacing & docked `alignOffset`s proportionally with zoom using unscaled root
    /// baselines so repeated Tabletop zoom in/out NEVER ratchets windows inward toward (0,0)!
    private func applyGlobalScaleChange(from oldScale: CGFloat, to newScale: CGFloat) {
        let ratio = Float(newScale / max(oldScale, 0.01))
        let oldScaleF = Float(max(oldScale, 0.01))
        let newScaleF = Float(newScale)
        globalUIScale = newScale
        savedModeGlobalScales[activeMode] = newScale
        persistModeGlobalScales()

        // 1. Scale floating root positions from unscaled baseline AND scale docked alignOffsets
        for i in windows.indices {
            if var link = windows[i].dockedTo {
                link.alignOffset *= ratio
                windows[i].dockedTo = link
            } else if windows[i].pinMode == .floating && windows[i].tabParentId == nil {
                let id = windows[i].id
                let basePos: SIMD3<Float>
                if let cached = unscaledRootPositions[id] {
                    basePos = cached
                } else {
                    let cur = windows[i].position
                    basePos = SIMD3<Float>(cur.x / oldScaleF, cur.y / oldScaleF, cur.z)
                    unscaledRootPositions[id] = basePos
                }
                let scaled = SIMD3<Float>(basePos.x * newScaleF, basePos.y * newScaleF, basePos.z)
                windows[i].position = clampPositionIfTabletop(
                    scaled,
                    halfW: effectiveHalfWidthMeters(for: windows[i]),
                    halfH: effectiveHalfHeightMeters(for: windows[i])
                )
            }
        }
        // 2. Recompute exact edge-to-edge docked positions with the new window sizes
        recomputeDockedLayout()
        // 3. Separate any non-docked windows that would still touch at extreme zoom
        for win in windows where win.isVisibleInSpace && win.pinMode == .floating && win.dockedTo == nil {
            resolveNonDockedOverlaps(movingId: win.id)
        }
        markLayoutDirty()
        persistLayouts()
    }

    private func captureUnscaledRootPositions() {
        let s = Float(max(globalUIScale, 0.01))
        for win in windows where win.pinMode == .floating && win.dockedTo == nil && win.tabParentId == nil {
            unscaledRootPositions[win.id] = SIMD3<Float>(win.position.x / s, win.position.y / s, win.position.z)
        }
    }

    func toggleHideAllElements() {
        areAllElementsHidden.toggle()
        markLayoutDirty()
    }

    func renameWindow(id: String, customTitle: String) {
        guard let idx = index(of: id) else { return }
        let trimmed = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        windows[idx].customTitle = trimmed.isEmpty ? nil : trimmed
        markLayoutDirty()
        persistLayouts()
    }

    private func markLayoutDirty() {
        layoutVersion &+= 1
    }

    // MARK: - Window Queries & Lifecycle

    func window(id: String) -> SpatialWindow? {
        windows.first { $0.id == id }
    }

    func window(kind: SpatialWindowKind) -> SpatialWindow? {
        windows.first { $0.id == kind.rawValue }
    }

    var visibleWindows: [SpatialWindow] {
        guard !areAllElementsHidden else { return [] }
        return windows.filter { $0.isVisibleInSpace }
    }

    var minimizedWindows: [SpatialWindow] {
        windows.filter { $0.isOpen && $0.isMinimized && $0.tabParentId == nil }
    }

    /// All duplicated & locked WAILA instances (whether floating, HUD-pinned, or 3D-tethered).
    var pinnedCopies: [SpatialWindow] {
        windows.filter { $0.isLockedCopy && $0.isOpen }
    }

    var hasWorldPinnedWindows: Bool {
        guard !areAllElementsHidden else { return false }
        return windows.contains {
            if !$0.isVisibleInSpace { return false }
            if case .worldObject = $0.pinMode { return true }
            return false
        }
    }

    var hasStatusBarWindows: Bool {
        guard !areAllElementsHidden else { return false }
        return windows.contains { $0.isVisibleInSpace && $0.pinMode == .statusBar }
    }

    func tabMembers(for hostId: String) -> [SpatialWindow] {
        guard let host = window(id: hostId) else { return [] }
        let children = windows.filter { $0.tabParentId == hostId && $0.isOpen }
        return [host] + children
    }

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
        savedModeGlobalScales[activeMode] = globalUIScale
        activeMode = mode
        globalUIScale = savedModeGlobalScales[mode] ?? 1.0

        let hadSaved = applySavedLayoutIfPresent(for: mode)
        if !hadSaved {
            var dynamicStagger: Int = 0
            for i in windows.indices {
                if !windows[i].isDynamicInstance {
                    windows[i].position = windows[i].kind.defaultPosition(for: mode)
                    windows[i].userScale = 1.0
                    windows[i].dockedTo = nil
                    windows[i].tabParentId = nil
                    windows[i].activeTabId = nil
                } else {
                    // Place dynamic GUIs & locked pins cleanly for this mode without inheriting the other mode's coords
                    windows[i].dockedTo = nil
                    windows[i].tabParentId = nil
                    windows[i].activeTabId = nil
                    if case .worldObject = windows[i].pinMode {
                        // Keep 3D world-anchored pins tethered to their Minecraft block
                    } else {
                        let base = windows[i].kind.defaultPosition(for: mode)
                        let s = Float(dynamicStagger % 4)
                        dynamicStagger += 1
                        let proposed = SIMD3<Float>(base.x + 0.05 * s, base.y - 0.06 * s, base.z + 0.02)
                        windows[i].position = clampPositionIfTabletop(
                            proposed,
                            halfW: effectiveHalfWidthMeters(for: windows[i]),
                            halfH: effectiveHalfHeightMeters(for: windows[i])
                        )
                    }
                }
            }
        }
        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        recomputeDockedLayout()
        for win in windows where win.isDynamicInstance && win.isVisibleInSpace && win.pinMode == .floating && win.dockedTo == nil {
            resolveNonDockedOverlaps(movingId: win.id)
        }
        captureUnscaledRootPositions()
        markLayoutDirty()
    }

    func open(_ kind: SpatialWindowKind) {
        if areAllElementsHidden { areAllElementsHidden = false }
        guard let idx = index(of: kind.rawValue) else { return }
        let wasClosed = !windows[idx].isOpen
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        if let hostId = windows[idx].tabParentId, let hostIdx = index(of: hostId) {
            windows[hostIdx].isOpen = true
            windows[hostIdx].isMinimized = false
            windows[hostIdx].activeTabId = windows[idx].id
            windows[hostIdx].zOrder = bumpZ()
        } else if wasClosed && windows[idx].dockedTo == nil {
            windows[idx].position = clampPositionIfTabletop(
                kind.defaultPosition(for: activeMode),
                halfW: effectiveHalfWidthMeters(for: windows[idx]),
                halfH: effectiveHalfHeightMeters(for: windows[idx])
            )
        }
        recomputeDockedLayout()
        markLayoutDirty()
        persistLayouts()
    }

    func close(id: String) {
        guard let idx = index(of: id) else { return }
        let win = windows[idx]
        if win.isLockedCopy {
            detachChildren(of: id)
            windows.remove(at: idx)
            removeWindowFromAllModeLayouts(id: id)
            removePinnedWailaImageCache(for: id)
            markLayoutDirty()
            persistLayouts()
            return
        }
        if let oldHostId = win.tabParentId, let hostIdx = index(of: oldHostId) {
            if windows[hostIdx].activeTabId == id {
                windows[hostIdx].activeTabId = oldHostId
            }
        }
        let kind = win.kind
        let isPoppedDash = win.isPoppedDashboard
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

        if isPoppedDash {
            windows.remove(at: idx)
            removeWindowFromAllModeLayouts(id: id)
            if activeSnapPreview?.sourceId == id || activeSnapPreview?.targetId == id {
                activeSnapPreview = nil
            }
            recomputeDockedLayout()
            markLayoutDirty()
            persistLayouts()
            return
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
        markLayoutDirty()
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
        markLayoutDirty()
        persistLayouts()
    }

    func restore(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        recomputeDockedLayout()
        markLayoutDirty()
        persistLayouts()
    }

    func toggle(_ kind: SpatialWindowKind) {
        if areAllElementsHidden {
            areAllElementsHidden = false
            markLayoutDirty()
            return
        }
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
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Tab Stacking

    func mergeIntoTab(sourceId: String, targetId: String) {
        guard sourceId != targetId,
              let srcIdx = index(of: sourceId),
              let dstIdx = index(of: targetId),
              !windows[srcIdx].isLockedCopy,
              !windows[dstIdx].isLockedCopy else { return }

        let realHostId = windows[dstIdx].tabParentId ?? targetId
        guard realHostId != sourceId, let hostIdx = index(of: realHostId) else { return }

        windows[srcIdx].dockedTo = nil
        detachChildren(of: sourceId)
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
        markLayoutDirty()
        persistLayouts()
    }

    func selectTab(hostId: String, tabId: String) {
        guard let hostIdx = index(of: hostId) else { return }
        windows[hostIdx].activeTabId = tabId
        windows[hostIdx].zOrder = bumpZ()
        markLayoutDirty()
    }

    func detachTab(tabId: String) {
        guard let idx = index(of: tabId), let hostId = windows[idx].tabParentId else { return }
        let hostPos = window(id: hostId)?.position ?? windows[idx].kind.defaultPosition
        let hostHalfW = window(id: hostId).map { effectiveHalfWidthMeters(for: $0) } ?? 0.16
        windows[idx].tabParentId = nil
        windows[idx].dockedTo = nil
        windows[idx].pinMode = .floating
        let offsetPos = SIMD3<Float>(
            hostPos.x + hostHalfW + effectiveHalfWidthMeters(for: windows[idx]) + 0.035,
            hostPos.y - 0.02,
            hostPos.z + 0.03
        )
        windows[idx].position = clampPositionIfTabletop(
            offsetPos,
            halfW: effectiveHalfWidthMeters(for: windows[idx]),
            halfH: effectiveHalfHeightMeters(for: windows[idx])
        )
        windows[idx].zOrder = bumpZ()

        if let hostIdx = index(of: hostId), windows[hostIdx].activeTabId == tabId {
            windows[hostIdx].activeTabId = hostId
        }
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Pin Modes & Duplicate-and-Lock WAILA Instances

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
            for i in windows.indices where windows[i].tabParentId == id {
                windows[i].tabParentId = nil
            }
            windows[idx].activeTabId = nil
        }
        recomputeDockedLayout()
        markLayoutDirty()
        persistLayouts()
    }

    /// Creates a brand-new independent WAILA instance locked to `(result.x, result.y, result.z)`
    /// floating right beside your current WAILA so you can position, dock, resize, or pin it anywhere
    /// WITHOUT locking or interrupting your primary WAILA Inspector!
    func duplicateAndLockInspector(result: InspectResult) {
        duplicateCounter += 1
        let copyId = "locked-waila-\(result.x)-\(result.y)-\(result.z)-\(UUID().uuidString.prefix(8))"
        let mainPos = window(kind: .inspector)?.position ?? SpatialWindowKind.inspector.defaultPosition
        let stagger = Float((duplicateCounter - 1) % 4)
        let spawnPos = clampPositionIfTabletop(
            SIMD3<Float>(
                mainPos.x - 0.04 * stagger,
                mainPos.y - 0.28 - 0.04 * stagger,
                mainPos.z + 0.04
            ),
            halfW: Float(SpatialWindowKind.inspector.baseSize.width * 0.90) / SpatialWindow.pointsPerMeter * 0.5,
            halfH: Float((SpatialWindowKind.inspector.baseSize.height + SpatialWindow.titleBarHeightPt) * 0.90) / SpatialWindow.pointsPerMeter * 0.5
        )
        let card = SpatialWindow(
            id: copyId,
            kind: .inspector,
            title: result.name,
            baseSize: SpatialWindowKind.inspector.baseSize,
            userScale: 0.90,
            position: spawnPos,
            isOpen: true,
            isMinimized: false,
            pinMode: .floating,
            dockedTo: nil,
            tabParentId: nil,
            activeTabId: nil,
            pinnedInspectSnapshot: result,
            zOrder: bumpZ()
        )
        windows.append(card)
        if let img = result.wailaImage {
            savePinnedWailaImageCache(img, for: copyId)
        }
        resolveNonDockedOverlaps(movingId: copyId)
        markLayoutDirty()
        persistLayouts()
    }

    /// 1-tap Duplicate, Lock, and tether directly above `(result.x, result.y, result.z)` in 3D space!
    func pinInspectorCopyIn3D(result: InspectResult) {
        let copyId = "pinned-inspector-\(result.x)-\(result.y)-\(result.z)"
        if let idx = index(of: copyId) {
            windows[idx].title = result.name
            windows[idx].pinnedInspectSnapshot = result
            windows[idx].validationError = nil
            windows[idx].pinMode = .worldObject(x: result.x, y: result.y, z: result.z)
            windows[idx].isOpen = true
            windows[idx].isMinimized = false
            windows[idx].zOrder = bumpZ()
            if let img = result.wailaImage {
                savePinnedWailaImageCache(img, for: copyId)
            }
            markLayoutDirty()
            persistLayouts()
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
        if let img = result.wailaImage {
            savePinnedWailaImageCache(img, for: copyId)
        }
        resolveNonDockedOverlaps(movingId: copyId)
        markLayoutDirty()
        persistLayouts()
    }

    /// Refreshes any locked/pinned WAILA copies matching the re-inspected block coordinates.
    func updatePinnedCopiesIfMatching(_ result: InspectResult) {
        var updated = false
        var metadataChanged = false
        for i in windows.indices {
            if let snap = windows[i].pinnedInspectSnapshot,
               snap.x == result.x && snap.y == result.y && snap.z == result.z {
                if snap.name != result.name || snap.status != result.status || snap.euText != result.euText {
                    metadataChanged = true
                }
                windows[i].title = result.name
                windows[i].pinnedInspectSnapshot = result
                windows[i].validationError = nil
                if let img = result.wailaImage {
                    savePinnedWailaImageCache(img, for: windows[i].id)
                }
                updated = true
            }
        }
        if updated {
            markLayoutDirty()
            if metadataChanged {
                persistLayouts()
            }
        }
    }

    /// Validates all persisted locked/duplicated WAILA elements against the live GTNH world on connect.
    func validatePersistedLockedElements(using bridge: BridgeClient) {
        guard bridge.isConnected else { return }
        for win in windows where win.isLockedCopy {
            guard let snap = win.pinnedInspectSnapshot else { continue }
            bridge.sendValidateRequest(
                validateId: win.id,
                x: snap.x,
                y: snap.y,
                z: snap.z,
                expectedName: snap.name
            )
        }
    }

    /// Re-validates one specific locked element (e.g. Retry button on an Invalid card).
    func validateLockedElement(id: String, using bridge: BridgeClient) {
        guard let win = window(id: id), let snap = win.pinnedInspectSnapshot else { return }
        bridge.sendValidateRequest(
            validateId: win.id,
            x: snap.x,
            y: snap.y,
            z: snap.z,
            expectedName: snap.name,
            liveRefresh: false
        )
    }

    /// Toggles background round-robin live WAILA refreshing (`Live` <-> `Frozen`) for a pinned WAILA card.
    func toggleLiveRefresh(id: String) {
        guard let idx = index(of: id), windows[idx].isLockedCopy else { return }
        windows[idx].isLiveRefreshEnabled.toggle()
        markLayoutDirty()
        persistLayouts()
    }

    /// Round-robin polls ONE visible, live-enabled pinned WAILA card per call (typically invoked at 1 Hz from telemetry).
    /// Skips minimized/hidden cards and lets the Java mod pixel-diff dedupe unchanged machines (0 bytes when idle!).
    func pollNextLivePinnedWaila(using bridge: BridgeClient) {
        guard bridge.isConnected && !areAllElementsHidden else { return }
        let liveCards = windows.filter {
            $0.isLockedCopy && $0.isVisibleInSpace && $0.isLiveRefreshEnabled && $0.pinnedInspectSnapshot != nil
        }
        guard !liveCards.isEmpty else { return }
        let card = liveCards[liveRefreshCursor % liveCards.count]
        liveRefreshCursor = (liveRefreshCursor + 1) % liveCards.count
        guard let snap = card.pinnedInspectSnapshot else { return }
        bridge.sendValidateRequest(
            validateId: card.id,
            x: snap.x,
            y: snap.y,
            z: snap.z,
            expectedName: snap.name,
            liveRefresh: true
        )
    }

    /// Handles `0x09` validation & one-shot live WAILA refresh responses for persisted locked elements
    /// without disturbing the primary WAILA stream.
    func applyValidationResult(_ result: InspectResult) {
        guard let vid = result.validateId, let idx = index(of: vid) else { return }
        if result.isValid == false {
            windows[idx].validationError = result.wailaError ?? "Block is no longer valid at (\(result.x), \(result.y), \(result.z))"
        } else {
            windows[idx].validationError = nil
            if let existing = windows[idx].pinnedInspectSnapshot {
                if let freshImage = result.wailaImage, !freshImage.isEmpty {
                    let merged = InspectResult(
                        x: existing.x, y: existing.y, z: existing.z, meta: existing.meta,
                        name: result.name.isEmpty ? existing.name : result.name,
                        mod: existing.mod, category: existing.category,
                        status: existing.status, statusColor: existing.statusColor,
                        progress: existing.progress, progressText: existing.progressText,
                        euText: existing.euText, lines: existing.lines, items: existing.items,
                        wailaImage: freshImage,
                        wailaImageWidth: result.wailaImageWidth ?? existing.wailaImageWidth,
                        wailaImageHeight: result.wailaImageHeight ?? existing.wailaImageHeight,
                        wailaError: nil, validateId: nil, isValid: true
                    )
                    windows[idx].pinnedInspectSnapshot = merged
                    savePinnedWailaImageCache(freshImage, for: vid)
                } else if let err = result.wailaError, existing.wailaImage == nil {
                    let merged = InspectResult(
                        x: existing.x, y: existing.y, z: existing.z, meta: existing.meta,
                        name: existing.name, mod: existing.mod, category: existing.category,
                        status: existing.status, statusColor: existing.statusColor,
                        progress: existing.progress, progressText: existing.progressText,
                        euText: existing.euText, lines: existing.lines, items: existing.items,
                        wailaImage: nil, wailaImageWidth: nil, wailaImageHeight: nil,
                        wailaError: err, validateId: nil, isValid: true
                    )
                    windows[idx].pinnedInspectSnapshot = merged
                }
            }
        }
        markLayoutDirty()
    }

    func clearAllPinnedCopies() {
        let removedIds = Set(windows.filter { $0.isLockedCopy }.map { $0.id })
        for id in removedIds {
            detachChildren(of: id)
            unscaledRootPositions.removeValue(forKey: id)
            removeWindowFromAllModeLayouts(id: id)
            removePinnedWailaImageCache(for: id)
        }
        windows.removeAll { $0.isLockedCopy }
        recomputeDockedLayout()
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Pop-Out Custom Built GUIs

    func poppedDashboardWindowId(for dashboardId: String) -> String {
        "popped-gui-\(dashboardId)"
    }

    func isDashboardPoppedOut(_ dashboardId: String) -> Bool {
        let winId = poppedDashboardWindowId(for: dashboardId)
        return windows.contains { $0.id == winId && $0.isOpen }
    }

    /// Pops out any Custom Built GUI into its own independent Spatial Window so multiple custom GUIs
    /// can float side-by-side, snap/dock edge-to-edge, merge into tabs, minimize, or pin to HUD / 3D world space!
    func popOutDashboard(_ spec: CustomDashboardSpec) {
        if areAllElementsHidden { areAllElementsHidden = false }
        let winId = poppedDashboardWindowId(for: spec.id)

        if let idx = index(of: winId) {
            windows[idx].title = spec.title
            windows[idx].isOpen = true
            windows[idx].isMinimized = false
            windows[idx].zOrder = bumpZ()
            if let hostId = windows[idx].tabParentId, let hostIdx = index(of: hostId) {
                windows[hostIdx].isOpen = true
                windows[hostIdx].isMinimized = false
                windows[hostIdx].activeTabId = winId
                windows[hostIdx].zOrder = bumpZ()
            }
            recomputeDockedLayout()
            markLayoutDirty()
            persistLayouts()
            return
        }

        let studioPos = window(kind: .dashboards)?.position ?? SpatialWindowKind.dashboards.defaultPosition
        let poppedCount = windows.filter { $0.isPoppedDashboard }.count
        let stagger = Float(poppedCount % 4)
        let baseHalfW = Float(SpatialWindowKind.dashboards.baseSize.width * 0.94) / SpatialWindow.pointsPerMeter * 0.5
        let baseHalfH = Float((SpatialWindowKind.dashboards.baseSize.height + SpatialWindow.titleBarHeightPt) * 0.94) / SpatialWindow.pointsPerMeter * 0.5
        let spawnPos = clampPositionIfTabletop(
            SIMD3<Float>(
                studioPos.x + baseHalfW * 2.0 + dockGapX + 0.03 * stagger,
                studioPos.y - 0.03 * stagger,
                studioPos.z + 0.02
            ),
            halfW: baseHalfW,
            halfH: baseHalfH
        )

        let card = SpatialWindow(
            id: winId,
            kind: .dashboards,
            title: spec.title,
            baseSize: SpatialWindowKind.dashboards.baseSize,
            userScale: 0.94,
            position: spawnPos,
            isOpen: true,
            isMinimized: false,
            pinMode: .floating,
            dockedTo: nil,
            tabParentId: nil,
            activeTabId: nil,
            pinnedInspectSnapshot: nil,
            poppedDashboardId: spec.id,
            zOrder: bumpZ()
        )
        windows.append(card)
        resolveNonDockedOverlaps(movingId: winId)
        markLayoutDirty()
        persistLayouts()
    }

    func focus(id: String) {
        guard let idx = index(of: id) else { return }
        windows[idx].zOrder = bumpZ()
        markLayoutDirty()
    }

    // MARK: - Presets & Reset

    func applyPreset(_ preset: SpatialLayoutPreset) {
        for i in windows.indices where !windows[i].isDynamicInstance {
            windows[i].dockedTo = nil
            windows[i].tabParentId = nil
            windows[i].activeTabId = nil
            windows[i].isOpen = false
            windows[i].isMinimized = false
            windows[i].userScale = 1.0
            windows[i].pinMode = .floating
            windows[i].position = windows[i].kind.defaultPosition(for: activeMode)
        }

        switch preset {
        case .defaultLayout:
            if let c = index(of: SpatialWindowKind.controls.rawValue) {
                windows[c].isOpen = true
                windows[c].position = SpatialWindowKind.controls.defaultPosition(for: activeMode)
            }
            if let w = index(of: SpatialWindowKind.inspector.rawValue) {
                windows[w].isOpen = false
                windows[w].position = SpatialWindowKind.inspector.defaultPosition(for: activeMode)
            }
            if let a = index(of: SpatialWindowKind.alerts.rawValue) {
                windows[a].isOpen = false
                windows[a].position = SpatialWindowKind.alerts.defaultPosition(for: activeMode)
            }

        case .factoryMonitor:
            if let c = index(of: SpatialWindowKind.controls.rawValue) {
                windows[c].isOpen = true
                windows[c].position = SpatialWindowKind.controls.defaultPosition(for: activeMode)
                windows[c].userScale = 0.94
            }
            if let w = index(of: SpatialWindowKind.inspector.rawValue) {
                windows[w].isOpen = true
                windows[w].position = SpatialWindowKind.inspector.defaultPosition(for: activeMode)
                windows[w].userScale = 0.92
            }
            if let a = index(of: SpatialWindowKind.alerts.rawValue) {
                windows[a].isOpen = true
                windows[a].userScale = 0.92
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
                windows[w].position = SpatialWindowKind.inspector.defaultPosition(for: activeMode)
            }
        }

        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
        recomputeDockedLayout()
        captureUnscaledRootPositions()
        markLayoutDirty()
        persistLayouts()
    }

    func resetLayout() {
        resetWorkspaceAnchor(for: activeMode)
        applyPreset(.defaultLayout)
    }

    /// 1-tap Auto-Tidy Arc: arranges all currently open floating windows into a symmetrical, zero-overlap
    /// curved cockpit arc centered at `x = 0` (1 row for <= 4 windows, balanced 2-row grid for 5+ windows).
    func autoTidyVisibleWindows() {
        let visibleFloating = windows.filter { $0.isVisibleInSpace && $0.pinMode == .floating }
        guard !visibleFloating.isEmpty else { return }

        let kindRank: (SpatialWindow) -> Int = { win in
            if win.isLockedCopy { return 60 }
            if win.isPoppedDashboard { return 50 }
            switch win.kind {
            case .controls: return 10
            case .dashboards: return 20
            case .inspector: return 30
            case .alerts: return 40
            case .environment: return 45
            }
        }
        let sorted = visibleFloating.sorted { a, b in
            let ra = kindRank(a)
            let rb = kindRank(b)
            if ra != rb { return ra < rb }
            return a.displayTitle < b.displayTitle
        }

        // Clear stale dock chains among floating windows so the tidy arc is completely clean
        for win in sorted {
            if let idx = index(of: win.id) {
                windows[idx].dockedTo = nil
            }
        }

        let rows: [[SpatialWindow]]
        if sorted.count <= 4 {
            rows = [sorted]
        } else {
            let split = (sorted.count + 1) / 2
            rows = [Array(sorted[..<split]), Array(sorted[split...])]
        }

        let rowHeights: [Float] = rows.map { row in
            row.map { effectiveHeightMeters(for: $0) }.max() ?? 0.30
        }
        let totalStackH = rowHeights.reduce(0, +) + Float(max(0, rows.count - 1)) * dockGapY
        var cursorY = totalStackH * 0.5 + 0.04

        for (rIdx, row) in rows.enumerated() {
            let rowH = rowHeights[rIdx]
            let centerY = cursorY - rowH * 0.5
            cursorY -= (rowH + dockGapY)

            // Compute exact cylindrical arc spans for every item in this row at radialOffset = 0
            let halfSpans: [Float] = row.map {
                halfWidthArcSpan(effectiveHalfWidthMeters(for: $0), radialOffset: 0, halfGap: dockGapX * 0.5)
            }
            let totalArc = halfSpans.reduce(Float(0)) { $0 + $1 * 2.0 }
            var cursorX = -totalArc * 0.5
            for (cIdx, win) in row.enumerated() {
                let hs = halfSpans[cIdx]
                let cx = cursorX + hs
                cursorX += hs * 2.0
                if let idx = index(of: win.id) {
                    let proposed = SIMD3<Float>(cx, centerY, 0.0)
                    windows[idx].position = clampPositionIfTabletop(
                        proposed,
                        halfW: effectiveHalfWidthMeters(for: windows[idx]),
                        halfH: effectiveHalfHeightMeters(for: windows[idx])
                    )
                }
            }
        }

        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
        captureUnscaledRootPositions()
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Named Custom HUD/UI Layouts (Save, Rename, Load, Delete)

    @discardableResult
    func saveCurrentLayout(named rawName: String) -> SavedSpatialLayout {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Layout \(savedLayouts.count + 1)" : trimmed

        var placements: [String: SpatialWindowPlacement] = [:]
        for win in windows where !win.isDynamicInstance {
            placements[win.id] = SpatialWindowPlacement(
                position: win.position,
                userScale: win.userScale,
                dockedTo: win.dockedTo,
                pinMode: win.pinMode,
                isOpen: win.isOpen,
                isMinimized: win.isMinimized,
                tabParentId: win.tabParentId,
                customTitle: win.customTitle
            )
        }
        let lockedToSave: [PersistedLockedElement] = windows.compactMap { win in
            guard win.isLockedCopy, let snap = win.pinnedInspectSnapshot else { return nil }
            return PersistedLockedElement(
                id: win.id, title: win.title, customTitle: win.customTitle,
                posX: win.position.x, posY: win.position.y, posZ: win.position.z,
                userScale: Double(win.userScale), pinMode: win.pinMode, dockedTo: win.dockedTo,
                snapshot: snap.strippingWailaImage(),
                isLiveRefreshEnabled: win.isLiveRefreshEnabled
            )
        }
        let poppedToSave: [PersistedPoppedDashboard] = windows.compactMap { win in
            guard let dashId = win.poppedDashboardId else { return nil }
            return PersistedPoppedDashboard(
                id: win.id, dashboardId: dashId, title: win.title, customTitle: win.customTitle,
                posX: win.position.x, posY: win.position.y, posZ: win.position.z,
                userScale: Double(win.userScale), pinMode: win.pinMode, dockedTo: win.dockedTo,
                isMinimized: win.isMinimized, tabParentId: win.tabParentId
            )
        }

        let anchor = workspaceAnchor(for: activeMode)
        let anchorArr: [Float] = [anchor.x, anchor.y, anchor.z]

        if let existingIdx = savedLayouts.firstIndex(where: {
            $0.name.caseInsensitiveCompare(name) == .orderedSame && ($0.mode ?? activeMode) == activeMode
        }) {
            let updated = SavedSpatialLayout(
                id: savedLayouts[existingIdx].id,
                name: name,
                createdAt: Date(),
                globalUIScale: Double(globalUIScale),
                placements: placements,
                lockedElements: lockedToSave,
                poppedDashboards: poppedToSave,
                mode: activeMode,
                workspaceOffset: anchorArr
            )
            savedLayouts[existingIdx] = updated
            persistNamedLayouts()
            return updated
        } else {
            let created = SavedSpatialLayout(
                id: "layout-\(UUID().uuidString.prefix(8))",
                name: name,
                createdAt: Date(),
                globalUIScale: Double(globalUIScale),
                placements: placements,
                lockedElements: lockedToSave,
                poppedDashboards: poppedToSave,
                mode: activeMode,
                workspaceOffset: anchorArr
            )
            savedLayouts.append(created)
            persistNamedLayouts()
            return created
        }
    }

    func loadSavedLayout(id: String) {
        guard let layout = savedLayouts.first(where: { $0.id == id }) else { return }
        areAllElementsHidden = false
        globalUIScale = min(max(CGFloat(layout.globalUIScale), 0.75), 1.60)
        savedModeGlobalScales[activeMode] = globalUIScale
        persistModeGlobalScales()

        if let arr = layout.workspaceOffset, arr.count == 3,
           (layout.mode == nil || layout.mode == activeMode) {
            setWorkspaceAnchor(SIMD3<Float>(arr[0], arr[1], arr[2]), for: activeMode, notify: true)
        }

        // Restore static core windows (apply userScale BEFORE clamping position, and close core windows absent from older layouts!)
        windows.removeAll { $0.isDynamicInstance }
        for i in windows.indices {
            if let p = layout.placements[windows[i].id] {
                windows[i].userScale = min(max(CGFloat(p.userScale), SpatialWindow.minScale), SpatialWindow.maxScale)
                windows[i].position = clampPositionIfTabletop(
                    p.position,
                    halfW: effectiveHalfWidthMeters(for: windows[i]),
                    halfH: effectiveHalfHeightMeters(for: windows[i])
                )
                windows[i].dockedTo = p.dockedTo
                windows[i].pinMode = p.pinMode
                windows[i].isOpen = p.isOpen
                windows[i].isMinimized = p.isMinimized
                windows[i].tabParentId = p.tabParentId
                windows[i].activeTabId = nil
                windows[i].customTitle = p.customTitle
            } else {
                windows[i].isOpen = false
                windows[i].isMinimized = false
                windows[i].dockedTo = nil
                windows[i].tabParentId = nil
                windows[i].activeTabId = nil
            }
        }
        // Restore locked WAILA cards (hydrating cached 1:1 WAILA PNGs from disk immediately!)
        for item in layout.lockedElements {
            guard index(of: item.id) == nil else { continue }
            let scale = min(max(CGFloat(item.userScale), SpatialWindow.minScale), SpatialWindow.maxScale)
            let halfW = Float(SpatialWindowKind.inspector.baseSize.width * scale * globalUIScale) / SpatialWindow.pointsPerMeter * 0.5
            let halfH = Float((SpatialWindowKind.inspector.baseSize.height + SpatialWindow.titleBarHeightPt) * scale * globalUIScale) / SpatialWindow.pointsPerMeter * 0.5
            let clampedPos = clampPositionIfTabletop(item.position, halfW: halfW, halfH: halfH)
            windows.append(SpatialWindow(
                id: item.id, kind: .inspector, title: item.title, customTitle: item.customTitle,
                baseSize: SpatialWindowKind.inspector.baseSize,
                userScale: scale,
                position: clampedPos, isOpen: true, isMinimized: false,
                pinMode: item.pinMode, dockedTo: item.dockedTo,
                tabParentId: nil, activeTabId: nil, pinnedInspectSnapshot: hydratePinnedSnapshot(item.snapshot, id: item.id),
                poppedDashboardId: nil, validationError: nil,
                isLiveRefreshEnabled: item.isLiveRefreshEnabled ?? true,
                zOrder: bumpZ()
            ))
        }
        // Restore popped-out Custom GUIs (preserving tabParentId!)
        for item in layout.poppedDashboards {
            guard index(of: item.id) == nil else { continue }
            let scale = min(max(CGFloat(item.userScale), SpatialWindow.minScale), SpatialWindow.maxScale)
            let halfW = Float(SpatialWindowKind.dashboards.baseSize.width * scale * globalUIScale) / SpatialWindow.pointsPerMeter * 0.5
            let halfH = Float((SpatialWindowKind.dashboards.baseSize.height + SpatialWindow.titleBarHeightPt) * scale * globalUIScale) / SpatialWindow.pointsPerMeter * 0.5
            let clampedPos = clampPositionIfTabletop(item.position, halfW: halfW, halfH: halfH)
            windows.append(SpatialWindow(
                id: item.id, kind: .dashboards, title: item.title, customTitle: item.customTitle,
                baseSize: SpatialWindowKind.dashboards.baseSize,
                userScale: scale,
                position: clampedPos, isOpen: true, isMinimized: item.isMinimized,
                pinMode: item.pinMode, dockedTo: item.dockedTo,
                tabParentId: item.tabParentId, activeTabId: nil, pinnedInspectSnapshot: nil,
                poppedDashboardId: item.dashboardId, validationError: nil, zOrder: bumpZ()
            ))
        }

        livePositions.removeAll()
        liveScales.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
        recomputeDockedLayout()
        captureUnscaledRootPositions()
        markLayoutDirty()
        persistLayouts()
    }

    func renameSavedLayout(id: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = savedLayouts.firstIndex(where: { $0.id == id }) else { return }
        savedLayouts[idx].name = trimmed
        persistNamedLayouts()
    }

    func deleteSavedLayout(id: String) {
        savedLayouts.removeAll { $0.id == id }
        persistNamedLayouts()
    }

    private func persistNamedLayouts() {
        guard !ephemeral else { return }
        if let data = try? JSONEncoder().encode(savedLayouts) {
            UserDefaults.standard.set(data, forKey: Self.namedLayoutsPersistenceKey)
        }
    }

    private func loadNamedLayouts() {
        guard let data = UserDefaults.standard.data(forKey: Self.namedLayoutsPersistenceKey),
              let decoded = try? JSONDecoder().decode([SavedSpatialLayout].self, from: data) else {
            return
        }
        savedLayouts = decoded
    }

    // MARK: - 3D Grab & Edge-to-Edge Magnetic Snap / Tab Stacking

    func currentPosition(for win: SpatialWindow) -> SIMD3<Float> {
        livePositions[win.id] ?? win.position
    }

    func currentScale(for win: SpatialWindow) -> CGFloat {
        (liveScales[win.id] ?? win.userScale) * globalUIScale
    }

    func effectiveWidthMeters(for win: SpatialWindow) -> Float {
        Float(win.displayBaseWidthPt * currentScale(for: win)) / SpatialWindow.pointsPerMeter
    }

    func effectiveHeightMeters(for win: SpatialWindow) -> Float {
        Float(win.totalBaseHeightPt * currentScale(for: win)) / SpatialWindow.pointsPerMeter
    }

    func effectiveHalfWidthMeters(for win: SpatialWindow) -> Float {
        effectiveWidthMeters(for: win) * 0.5
    }

    func effectiveHalfHeightMeters(for win: SpatialWindow) -> Float {
        effectiveHeightMeters(for: win) * 0.5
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
        if let startPos = dragStartPositions[id] {
            dragStartWorldPos = SpatialWindowRig.projectToCockpit(startPos).0
        }
        markLayoutDirty()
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
                        dragStartPositions[cid] = w.position
                    }
                }
            } else {
                let nudgedWorld = dragStartWorldPos + deltaWorkspace * 0.25
                livePositions[id] = SpatialWindowRig.unprojectFromCockpit(nudgedWorld)
                return
            }
        }

        let win = windows[idx]
        // Map true 3D hand drag point back onto cylindrical orbit `(arcX, y, radialOffset)` — ZERO double-Z drift!
        let draggedWorld = dragStartWorldPos + deltaWorkspace
        let unclamped = SpatialWindowRig.unprojectFromCockpit(draggedWorld)
        let proposedPos = clampPositionIfTabletop(
            unclamped,
            halfW: effectiveHalfWidthMeters(for: win),
            halfH: effectiveHalfHeightMeters(for: win)
        )
        let appliedDelta = proposedPos - startPos

        livePositions[id] = proposedPos
        for cid in dragMovedClusterIds where cid != id {
            if let cStart = dragStartPositions[cid], let cw = window(id: cid) {
                livePositions[cid] = clampPositionIfTabletop(
                    cStart + appliedDelta,
                    halfW: effectiveHalfWidthMeters(for: cw),
                    halfH: effectiveHalfHeightMeters(for: cw)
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
                    halfW: effectiveHalfWidthMeters(for: windows[cIdx]),
                    halfH: effectiveHalfHeightMeters(for: windows[cIdx])
                )
            }
        }
        if let snap = liveSnapPreview, snap.sourceId == id, let idx = index(of: id) {
            switch snap.kind {
            case .tabMerge:
                mergeIntoTab(sourceId: id, targetId: snap.targetId)

            case .edge(let edge):
                var finalAlignOffset = snap.alignOffset
                if (edge == .left || edge == .right), let target = window(id: snap.targetId) {
                    let srcH = max(0.05, windows[idx].heightMeters)
                    let ratio = target.heightMeters / srcH
                    if ratio >= 0.78 && ratio <= 1.28 {
                        let matched = windows[idx].userScale * CGFloat(ratio)
                        windows[idx].userScale = min(max(matched, SpatialWindow.minScale), SpatialWindow.maxScale)
                        // When heights match, keep vertical centers flush instead of carrying a stale pre-scale offset
                        if abs(finalAlignOffset) < 0.08 {
                            finalAlignOffset = 0.0
                        }
                    }
                }
                let moveDelta = snap.snappedPosition - windows[idx].position
                windows[idx].position = snap.snappedPosition
                windows[idx].dockedTo = DockLink(
                    targetId: snap.targetId,
                    edge: edge,
                    alignOffset: finalAlignOffset
                )
                for cid in dragMovedClusterIds where cid != id {
                    if let cIdx = index(of: cid) {
                        windows[cIdx].position += moveDelta
                    }
                }
                recomputeDockedLayout()
            }
        } else {
            // Dropped free without docking: gently push clear if overlapping another window
            resolveNonDockedOverlaps(movingId: id)
        }
        livePositions.removeAll()
        liveSnapPreview = nil
        draggingWindowId = nil
        if activeSnapPreview != nil { activeSnapPreview = nil }
        dragStartPositions.removeAll()
        dragMovedClusterIds.removeAll()
        dragWasDockedChild = false
        captureUnscaledRootPositions()
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Dual-Corner Resize (Bottom-Left & Bottom-Right)

    func beginResize(id: String, corner: ResizeCorner = .bottomRight) {
        guard let idx = index(of: id) else { return }
        focus(id: id)
        resizingWindowId = id
        resizeCorner = corner
        resizeStartScale = windows[idx].userScale
        resizeStartPos = windows[idx].position
        resizeStartHalfSize = SIMD2<Float>(
            effectiveHalfWidthMeters(for: windows[idx]),
            effectiveHalfHeightMeters(for: windows[idx])
        )
        livePositions.removeAll()
        liveScales.removeAll()
        livePositions[id] = resizeStartPos
        liveScales[id] = resizeStartScale
        markLayoutDirty()
    }

    func updateResize(id: String, deltaWorkspace: SIMD3<Float>) {
        guard resizingWindowId == id, let idx = index(of: id) else { return }
        let startW = max(0.05, resizeStartHalfSize.x * 2.0)
        let startH = max(0.05, resizeStartHalfSize.y * 2.0)
        let widthDelta = (resizeCorner == .bottomRight) ? deltaWorkspace.x : -deltaWorkspace.x
        let ratioX = (startW + widthDelta) / startW
        let ratioY = (startH - deltaWorkspace.y) / startH
        let factor = CGFloat(abs(deltaWorkspace.x) >= abs(deltaWorkspace.y) ? ratioX : ratioY)
        let nextScale = min(max(resizeStartScale * factor, SpatialWindow.minScale), SpatialWindow.maxScale)

        liveScales[id] = nextScale
        let win = windows[idx]
        let effScale = nextScale * globalUIScale
        let newHalfW = Float(win.baseSize.width * effScale) / SpatialWindow.pointsPerMeter * 0.5
        let newHalfH = Float(win.totalBaseHeightPt * effScale) / SpatialWindow.pointsPerMeter * 0.5
        let topY = resizeStartPos.y + resizeStartHalfSize.y

        let nextCenterX: Float
        if resizeCorner == .bottomRight {
            let anchorLeftX = resizeStartPos.x - resizeStartHalfSize.x
            nextCenterX = anchorLeftX + newHalfW
        } else {
            let anchorRightX = resizeStartPos.x + resizeStartHalfSize.x
            nextCenterX = anchorRightX - newHalfW
        }
        let nextPos = SIMD3<Float>(nextCenterX, topY - newHalfH, resizeStartPos.z)
        livePositions[id] = nextPos

        // Live-reflow any docked children while resizing so they NEVER overlap or drift during drag!
        let oldCenter = resizeStartPos
        let resizeRatio = Float(nextScale / max(resizeStartScale, 0.01))
        for child in windows where child.isVisibleInSpace && child.dockedTo?.targetId == id {
            guard let link = child.dockedTo else { continue }
            let sumW = newHalfW + effectiveHalfWidthMeters(for: child) + dockGapX
            let sumH = newHalfH + effectiveHalfHeightMeters(for: child) + dockGapY
            let scaledAlign = link.alignOffset * resizeRatio
            let expected: SIMD3<Float>
            switch link.edge {
            case .right: expected = SIMD3<Float>(nextPos.x + sumW, nextPos.y + scaledAlign, nextPos.z)
            case .left: expected = SIMD3<Float>(nextPos.x - sumW, nextPos.y + scaledAlign, nextPos.z)
            case .top: expected = SIMD3<Float>(nextPos.x + scaledAlign, nextPos.y + sumH, nextPos.z)
            case .bottom: expected = SIMD3<Float>(nextPos.x + scaledAlign, nextPos.y - sumH, nextPos.z)
            }
            livePositions[child.id] = expected
            _ = oldCenter
        }
    }

    func endResize(id: String) {
        guard resizingWindowId == id else { return }
        let ratio: Float
        if let idx = index(of: id) {
            let finalScale = liveScales[id] ?? windows[idx].userScale
            ratio = Float(finalScale / max(resizeStartScale, 0.01))
            windows[idx].userScale = finalScale
            if let p = livePositions[id] {
                windows[idx].position = clampPositionIfTabletop(
                    p,
                    halfW: effectiveHalfWidthMeters(for: windows[idx]),
                    halfH: effectiveHalfHeightMeters(for: windows[idx])
                )
            }
            for i in windows.indices where windows[i].dockedTo?.targetId == id {
                windows[i].dockedTo?.alignOffset *= ratio
            }
        } else {
            ratio = 1.0
        }
        _ = ratio
        livePositions.removeAll()
        liveScales.removeAll()
        resizingWindowId = nil
        recomputeDockedLayout()
        resolveNonDockedOverlaps(movingId: id)
        markLayoutDirty()
        persistLayouts()
    }

    // MARK: - Tabletop Bounds Soft-Clamp (2.00m x 1.45m x 2.00m Volume + 150° Cylindrical Orbit)

    private func clampPositionIfTabletop(_ pos: SIMD3<Float>, halfW: Float, halfH: Float) -> SIMD3<Float> {
        guard activeMode == .tabletop else { return pos }
        // Allow wide cylindrical wraparound arc while keeping depth safely inside the 2.00m volumetric bounds
        let maxX = max(1.05, 1.65 - halfW)
        let maxY = max(0.36, 0.68 - halfH)
        let minY = min(-0.32, -0.64 + halfH)
        return SIMD3<Float>(
            min(max(pos.x, -maxX), maxX),
            min(max(pos.y, minY), maxY),
            min(max(pos.z, -0.48), 0.48)
        )
    }

    /// Exact cylindrical tangent-chord arc spacing (in `pos.x` arc-length meters) between two flat panels
    /// of half-widths `halfW1` and `halfW2` at radial depth offset `z` so curved snapped edges NEVER clip!
    private func horizontalArcSpacing(halfW1: Float, halfW2: Float, radialOffset z: Float, gap: Float? = nil) -> Float {
        let orbitR = SpatialWindowRig.orbitRadiusMeters
        let radialR = min(max(orbitR - z, 0.72), 2.35)
        let g = gap ?? dockGapX
        let theta1 = atan((halfW1 + g * 0.5) / radialR)
        let theta2 = atan((halfW2 + g * 0.5) / radialR)
        return orbitR * (theta1 + theta2)
    }

    /// Exact cylindrical arc-length distance from a panel's center to its outer edge + half-gap at depth `z`.
    private func halfWidthArcSpan(_ halfW: Float, radialOffset z: Float, halfGap: Float = 0) -> Float {
        let orbitR = SpatialWindowRig.orbitRadiusMeters
        let radialR = min(max(orbitR - z, 0.72), 2.35)
        return orbitR * atan((halfW + halfGap) / radialR)
    }

    // MARK: - Magnetic Edge Snap & Center-Drop Tab Merge

    private func findBestSnapCandidate(
        for sourceId: String,
        proposedPos: SIMD3<Float>,
        excluding: Set<String>
    ) -> SnapCandidate? {
        guard let src = window(id: sourceId) else { return nil }

        let srcW = effectiveWidthMeters(for: src)
        let srcH = effectiveHeightMeters(for: src)
        let srcHalfW = srcW * 0.5
        let srcHalfH = srcH * 0.5

        if !src.isLockedCopy && excluding.count == 1 {
            var bestTab: SnapCandidate? = nil
            var bestTabDist: Float = tabMergeRadiusMeters
            for target in windows where target.isVisibleInSpace
                && target.pinMode == .floating
                && !target.isLockedCopy
                && !excluding.contains(target.id) {
                if abs(proposedPos.z - target.position.z) > 0.22 { continue }
                let tgtW = effectiveWidthMeters(for: target)
                let tgtH = effectiveHeightMeters(for: target)
                let tgtHalfH = tgtH * 0.5
                let distXY = hypot(proposedPos.x - target.position.x, proposedPos.y - target.position.y)
                let titleBarY = target.position.y + tgtHalfH - 0.025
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
                        highlightSize: SIMD3<Float>(max(0.12, tgtW * 0.92), 0.012, 0.010),
                        ghostSize: SIMD2<Float>(tgtW, tgtH)
                    )
                }
            }
            if let bestTab { return bestTab }
        }

        var best: SnapCandidate? = nil
        var bestDist: Float = snapThresholdMeters

        for target in windows where target.isVisibleInSpace && target.pinMode == .floating && !excluding.contains(target.id) {
            if abs(proposedPos.z - target.position.z) > snapMaxZDiffMeters { continue }
            let tgtW = effectiveWidthMeters(for: target)
            let tgtH = effectiveHeightMeters(for: target)
            let tgtHalfW = tgtW * 0.5
            let tgtHalfH = tgtH * 0.5
            let sumHalfW = horizontalArcSpacing(halfW1: srcHalfW, halfW2: tgtHalfW, radialOffset: target.position.z)
            let sumHalfH = srcHalfH + tgtHalfH + dockGapY
            let tgtEdgeArc = halfWidthArcSpan(tgtHalfW, radialOffset: target.position.z, halfGap: dockGapX * 0.5)

            let heightMatchRatio = target.heightMeters / max(0.05, src.heightMeters)
            let sidePreviewMult: Float = (heightMatchRatio >= 0.78 && heightMatchRatio <= 1.28) ? heightMatchRatio : 1.0
            let sideGhostSize = SIMD2<Float>(srcW * sidePreviewMult, srcH * sidePreviewMult)
            let verticalGhostSize = SIMD2<Float>(srcW, srcH)

            let rightX = target.position.x + sumHalfW
            let rightDist = abs(proposedPos.x - rightX)
            let yOverlap = abs(proposedPos.y - target.position.y) <= (srcHalfH + tgtHalfH + 0.04)
            if yOverlap && rightDist < bestDist {
                let alignedY = alignCrossAxis(srcPos: proposedPos.y, srcHalf: srcHalfH, dstPos: target.position.y, dstHalf: tgtHalfH)
                let candPos = SIMD3<Float>(rightX, alignedY, target.position.z)
                if !wouldOverlapAnyWindow(center: candPos, halfW: srcHalfW, halfH: srcHalfH, excluding: excluding.union([target.id])) {
                    bestDist = rightDist
                    let seamX = target.position.x + tgtEdgeArc
                    let seamH = min(srcH, tgtH) * 0.86
                    best = SnapCandidate(
                        sourceId: sourceId, targetId: target.id, kind: .edge(.right),
                        alignOffset: alignedY - target.position.y,
                        snappedPosition: candPos,
                        highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                        highlightSize: SIMD3<Float>(0.007, max(0.08, seamH), 0.007),
                        ghostSize: sideGhostSize
                    )
                }
            }

            let leftX = target.position.x - sumHalfW
            let leftDist = abs(proposedPos.x - leftX)
            if yOverlap && leftDist < bestDist {
                let alignedY = alignCrossAxis(srcPos: proposedPos.y, srcHalf: srcHalfH, dstPos: target.position.y, dstHalf: tgtHalfH)
                let candPos = SIMD3<Float>(leftX, alignedY, target.position.z)
                if !wouldOverlapAnyWindow(center: candPos, halfW: srcHalfW, halfH: srcHalfH, excluding: excluding.union([target.id])) {
                    bestDist = leftDist
                    let seamX = target.position.x - tgtEdgeArc
                    let seamH = min(srcH, tgtH) * 0.86
                    best = SnapCandidate(
                        sourceId: sourceId, targetId: target.id, kind: .edge(.left),
                        alignOffset: alignedY - target.position.y,
                        snappedPosition: candPos,
                        highlightCenter: SIMD3<Float>(seamX, (alignedY + target.position.y) * 0.5, target.position.z),
                        highlightSize: SIMD3<Float>(0.007, max(0.08, seamH), 0.007),
                        ghostSize: sideGhostSize
                    )
                }
            }

            let topY = target.position.y + sumHalfH
            let topDist = abs(proposedPos.y - topY)
            let xOverlap = abs(proposedPos.x - target.position.x) <= (sumHalfW + 0.04)
            if xOverlap && topDist < bestDist {
                let alignedX = alignCrossAxis(
                    srcPos: proposedPos.x,
                    srcHalf: halfWidthArcSpan(srcHalfW, radialOffset: target.position.z),
                    dstPos: target.position.x,
                    dstHalf: halfWidthArcSpan(tgtHalfW, radialOffset: target.position.z)
                )
                let candPos = SIMD3<Float>(alignedX, topY, target.position.z)
                if !wouldOverlapAnyWindow(center: candPos, halfW: srcHalfW, halfH: srcHalfH, excluding: excluding.union([target.id])) {
                    bestDist = topDist
                    let seamY = target.position.y + tgtHalfH + dockGapY * 0.5
                    let seamW = min(srcW, tgtW) * 0.86
                    best = SnapCandidate(
                        sourceId: sourceId, targetId: target.id, kind: .edge(.top),
                        alignOffset: alignedX - target.position.x,
                        snappedPosition: candPos,
                        highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                        highlightSize: SIMD3<Float>(max(0.08, seamW), 0.007, 0.007),
                        ghostSize: verticalGhostSize
                    )
                }
            }

            let bottomY = target.position.y - sumHalfH
            let bottomDist = abs(proposedPos.y - bottomY)
            if xOverlap && bottomDist < bestDist {
                let alignedX = alignCrossAxis(
                    srcPos: proposedPos.x,
                    srcHalf: halfWidthArcSpan(srcHalfW, radialOffset: target.position.z),
                    dstPos: target.position.x,
                    dstHalf: halfWidthArcSpan(tgtHalfW, radialOffset: target.position.z)
                )
                let candPos = SIMD3<Float>(alignedX, bottomY, target.position.z)
                if !wouldOverlapAnyWindow(center: candPos, halfW: srcHalfW, halfH: srcHalfH, excluding: excluding.union([target.id])) {
                    bestDist = bottomDist
                    let seamY = target.position.y - tgtHalfH - dockGapY * 0.5
                    let seamW = min(srcW, tgtW) * 0.86
                    best = SnapCandidate(
                        sourceId: sourceId, targetId: target.id, kind: .edge(.bottom),
                        alignOffset: alignedX - target.position.x,
                        snappedPosition: candPos,
                        highlightCenter: SIMD3<Float>((alignedX + target.position.x) * 0.5, seamY, target.position.z),
                        highlightSize: SIMD3<Float>(max(0.08, seamW), 0.007, 0.007),
                        ghostSize: verticalGhostSize
                    )
                }
            }
        }
        return best
    }

    /// Returns `true` if placing a window rectangle at `center` would overlap any other visible floating window.
    private func wouldOverlapAnyWindow(
        center: SIMD3<Float>,
        halfW: Float,
        halfH: Float,
        excluding: Set<String>
    ) -> Bool {
        let padX: Float = dockGapX * 0.45
        let padY: Float = dockGapY * 0.45
        for other in windows where other.isVisibleInSpace && other.pinMode == .floating && !excluding.contains(other.id) {
            if abs(center.z - other.position.z) > 0.22 { continue }
            let oHalfW = effectiveHalfWidthMeters(for: other)
            let oHalfH = effectiveHalfHeightMeters(for: other)
            let minArcX = horizontalArcSpacing(halfW1: halfW, halfW2: oHalfW, radialOffset: (center.z + other.position.z) * 0.5, gap: padX)
            let overlapX = minArcX - abs(center.x - other.position.x)
            let overlapY = (halfH + oHalfH + padY) - abs(center.y - other.position.y)
            if overlapX > 0.005 && overlapY > 0.005 {
                return true
            }
        }
        return false
    }

    /// Gently resolves overlaps for an undocked window (or newly spawned locked copy) by pushing along
    /// the axis of minimum penetration so floating cards never stack unreadably on top of each other.
    private func resolveNonDockedOverlaps(movingId: String) {
        guard let idx = index(of: movingId),
              windows[idx].isVisibleInSpace,
              windows[idx].pinMode == .floating,
              windows[idx].dockedTo == nil else { return }

        let cluster = collectSubtree(rootId: movingId)
        for _ in 0..<4 {
            let win = windows[idx]
            let hw = effectiveHalfWidthMeters(for: win)
            let hh = effectiveHalfHeightMeters(for: win)
            var totalPush = SIMD3<Float>.zero

            for other in windows where other.isVisibleInSpace && other.pinMode == .floating && !cluster.contains(other.id) {
                if abs(win.position.z - other.position.z) > 0.22 { continue }
                let ohw = effectiveHalfWidthMeters(for: other)
                let ohh = effectiveHalfHeightMeters(for: other)
                let dx = win.position.x - other.position.x
                let dy = win.position.y - other.position.y
                let minArcX = horizontalArcSpacing(halfW1: hw, halfW2: ohw, radialOffset: (win.position.z + other.position.z) * 0.5)
                let penX = minArcX - abs(dx)
                let penY = (hh + ohh + dockGapY) - abs(dy)
                if penX > 0.004 && penY > 0.004 {
                    if penX <= penY {
                        totalPush.x += (dx >= 0 ? penX : -penX)
                    } else {
                        totalPush.y += (dy >= 0 ? penY : -penY)
                    }
                }
            }
            if simd_length(totalPush) < 0.002 { break }
            for cid in cluster {
                if let cIdx = index(of: cid) {
                    windows[cIdx].position += totalPush
                }
            }
        }
        recomputeDockedLayout()
    }

    private func alignCrossAxis(srcPos: Float, srcHalf: Float, dstPos: Float, dstHalf: Float) -> Float {
        // Generous flush-edge & center alignment tolerance (~5.8 cm) so snapped panels line up cleanly
        let alignTol: Float = 0.058
        if abs(srcPos - dstPos) < alignTol { return dstPos }
        let highAligned = (dstPos + dstHalf) - srcHalf
        if abs(srcPos - highAligned) < alignTol { return highAligned }
        let lowAligned = (dstPos - dstHalf) + srcHalf
        if abs(srcPos - lowAligned) < alignTol { return lowAligned }
        return srcPos
    }

    /// Breaks any self-dock links, missing targets, or dock cycles before computing positions.
    private func sanitizeDockGraph() {
        var validIds = Set<String>()
        for w in windows where w.isVisibleInSpace && w.pinMode == .floating {
            validIds.insert(w.id)
        }
        for i in windows.indices {
            guard let link = windows[i].dockedTo else { continue }
            if link.targetId == windows[i].id || !validIds.contains(link.targetId) {
                windows[i].dockedTo = nil
            }
        }
        // Detect and break cycles via visited chain walk
        for i in windows.indices {
            guard windows[i].dockedTo != nil else { continue }
            var visited: Set<String> = [windows[i].id]
            var cur = windows[i].dockedTo?.targetId
            while let tid = cur {
                if !visited.insert(tid).inserted {
                    windows[i].dockedTo = nil
                    break
                }
                cur = window(id: tid)?.dockedTo?.targetId
            }
        }
    }

    private func recomputeDockedLayout() {
        sanitizeDockGraph()
        let maxPasses = max(4, windows.count + 1)
        for _ in 0..<maxPasses {
            var changed = false
            for i in windows.indices {
                guard windows[i].isVisibleInSpace, let link = windows[i].dockedTo else { continue }
                guard let parent = window(id: link.targetId), parent.isVisibleInSpace else {
                    windows[i].dockedTo = nil
                    continue
                }
                let src = windows[i]
                let sumW = horizontalArcSpacing(
                    halfW1: effectiveHalfWidthMeters(for: src),
                    halfW2: effectiveHalfWidthMeters(for: parent),
                    radialOffset: parent.position.z
                )
                let sumH = effectiveHalfHeightMeters(for: src) + effectiveHalfHeightMeters(for: parent) + dockGapY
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

    private func removeWindowFromAllModeLayouts(id: String) {
        for mode in [SpatialViewMode.tabletop, .immersive] {
            savedModeLayouts[mode]?.removeValue(forKey: id)
        }
    }

    private func snapshotCurrentModeLayout() {
        var snapshot: [String: SpatialWindowPlacement] = [:]
        // Capture EVERY window: core menus, popped-out Custom GUIs, AND locked/pinned WAILA cards!
        for win in windows {
            snapshot[win.id] = SpatialWindowPlacement(
                position: win.position,
                userScale: win.userScale,
                dockedTo: win.dockedTo,
                pinMode: win.pinMode,
                isOpen: win.isOpen,
                isMinimized: win.isMinimized,
                tabParentId: win.tabParentId,
                customTitle: win.customTitle
            )
        }
        savedModeLayouts[activeMode] = snapshot
    }

    @discardableResult
    private func applySavedLayoutIfPresent(for mode: SpatialViewMode) -> Bool {
        guard let restored = savedModeLayouts[mode], !restored.isEmpty else { return false }
        var dynamicStagger: Int = 0
        for i in windows.indices {
            if let p = restored[windows[i].id] {
                windows[i].userScale = min(max(CGFloat(p.userScale), SpatialWindow.minScale), SpatialWindow.maxScale)
                windows[i].position = clampPositionIfTabletop(
                    p.position,
                    halfW: effectiveHalfWidthMeters(for: windows[i]),
                    halfH: effectiveHalfHeightMeters(for: windows[i])
                )
                windows[i].dockedTo = p.dockedTo
                windows[i].pinMode = p.pinMode
                windows[i].isOpen = p.isOpen
                windows[i].isMinimized = p.isMinimized
                windows[i].tabParentId = p.tabParentId
                windows[i].customTitle = p.customTitle
            } else if windows[i].isDynamicInstance {
                // Newly created GUI/pin has no saved placement in this mode yet: keep 3D world pins on their block,
                // otherwise spawn at a clean mode-local default instead of leaking the other mode's position!
                windows[i].dockedTo = nil
                windows[i].tabParentId = nil
                windows[i].activeTabId = nil
                if case .worldObject = windows[i].pinMode {
                    // Keep 3D block pin tethered cleanly in both modes until user repositions it here
                } else {
                    let base = windows[i].kind.defaultPosition(for: mode)
                    let s = Float(dynamicStagger % 4)
                    dynamicStagger += 1
                    let proposed = SIMD3<Float>(base.x + 0.05 * s, base.y - 0.06 * s, base.z + 0.02)
                    windows[i].position = clampPositionIfTabletop(
                        proposed,
                        halfW: effectiveHalfWidthMeters(for: windows[i]),
                        halfH: effectiveHalfHeightMeters(for: windows[i])
                    )
                }
            }
        }
        return true
    }

    private func persistLayouts() {
        guard !ephemeral else { return }
        snapshotCurrentModeLayout()
        var stringKeyed: [String: [String: SpatialWindowPlacement]] = [:]
        for (mode, map) in savedModeLayouts {
            stringKeyed[mode.rawValue] = map
        }
        if let data = try? JSONEncoder().encode(stringKeyed) {
            UserDefaults.standard.set(data, forKey: Self.persistenceKey)
        }
        let lockedToSave: [PersistedLockedElement] = windows.compactMap { win in
            guard win.isLockedCopy, let snap = win.pinnedInspectSnapshot else { return nil }
            return PersistedLockedElement(
                id: win.id,
                title: win.title,
                customTitle: win.customTitle,
                posX: win.position.x,
                posY: win.position.y,
                posZ: win.position.z,
                userScale: Double(win.userScale),
                pinMode: win.pinMode,
                dockedTo: win.dockedTo,
                snapshot: snap.strippingWailaImage(),
                isLiveRefreshEnabled: win.isLiveRefreshEnabled
            )
        }
        if let data = try? JSONEncoder().encode(lockedToSave) {
            UserDefaults.standard.set(data, forKey: Self.lockedPersistenceKey)
        }
        let poppedToSave: [PersistedPoppedDashboard] = windows.compactMap { win in
            guard let dashId = win.poppedDashboardId else { return nil }
            return PersistedPoppedDashboard(
                id: win.id,
                dashboardId: dashId,
                title: win.title,
                customTitle: win.customTitle,
                posX: win.position.x,
                posY: win.position.y,
                posZ: win.position.z,
                userScale: Double(win.userScale),
                pinMode: win.pinMode,
                dockedTo: win.dockedTo,
                isMinimized: win.isMinimized,
                tabParentId: win.tabParentId
            )
        }
        if let data = try? JSONEncoder().encode(poppedToSave) {
            UserDefaults.standard.set(data, forKey: Self.poppedDashboardsPersistenceKey)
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

    private func persistModeGlobalScales() {
        guard !ephemeral else { return }
        var map: [String: Double] = [:]
        for (m, s) in savedModeGlobalScales {
            map[m.rawValue] = Double(s)
        }
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: Self.modeGlobalScaleKey)
        }
    }

    private func loadPersistedModeGlobalScales() {
        if let data = UserDefaults.standard.data(forKey: Self.modeGlobalScaleKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            for (k, v) in decoded {
                if let mode = SpatialViewMode(rawValue: k), v >= 0.75 && v <= 1.60 {
                    savedModeGlobalScales[mode] = CGFloat(v)
                }
            }
            return
        }
        // Migrate legacy single global scale into both modes as initial baseline
        let legacy = UserDefaults.standard.double(forKey: Self.globalScaleKey)
        if legacy >= 0.75 && legacy <= 1.60 {
            savedModeGlobalScales[.tabletop] = CGFloat(legacy)
            savedModeGlobalScales[.immersive] = CGFloat(legacy)
        }
    }

    private func persistWorkspaceAnchors() {
        guard !ephemeral else { return }
        var map: [String: [Float]] = [:]
        for (m, pos) in savedWorkspaceAnchors {
            map[m.rawValue] = [pos.x, pos.y, pos.z]
        }
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: Self.modeWorkspaceAnchorKey)
        }
    }

    private func loadPersistedWorkspaceAnchors() {
        if let data = UserDefaults.standard.data(forKey: Self.modeWorkspaceAnchorKey),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: data) {
            for (k, arr) in decoded where arr.count == 3 {
                if let mode = SpatialViewMode(rawValue: k) {
                    savedWorkspaceAnchors[mode] = SIMD3<Float>(arr[0], arr[1], arr[2])
                }
            }
            return
        }
        // Migrate only `.immersive` from v1 so `.tabletop` cleanly adopts the reversed front-UI default `(0, -0.02, +0.44)`
        if let legacyData = UserDefaults.standard.data(forKey: Self.legacyModeWorkspaceAnchorKey),
           let decoded = try? JSONDecoder().decode([String: [Float]].self, from: legacyData),
           let imm = decoded[SpatialViewMode.immersive.rawValue], imm.count == 3 {
            savedWorkspaceAnchors[.immersive] = SIMD3<Float>(imm[0], imm[1], imm[2])
        }
    }

    private func loadPersistedLockedElements() {
        guard let data = UserDefaults.standard.data(forKey: Self.lockedPersistenceKey),
              let decoded = try? JSONDecoder().decode([PersistedLockedElement].self, from: data) else {
            return
        }
        for item in decoded {
            guard index(of: item.id) == nil else { continue }
            let card = SpatialWindow(
                id: item.id,
                kind: .inspector,
                title: item.title,
                customTitle: item.customTitle,
                baseSize: SpatialWindowKind.inspector.baseSize,
                userScale: min(max(CGFloat(item.userScale), SpatialWindow.minScale), SpatialWindow.maxScale),
                position: item.position,
                isOpen: true,
                isMinimized: false,
                pinMode: item.pinMode,
                dockedTo: item.dockedTo,
                tabParentId: nil,
                activeTabId: nil,
                pinnedInspectSnapshot: hydratePinnedSnapshot(item.snapshot, id: item.id),
                validationError: nil,
                isLiveRefreshEnabled: item.isLiveRefreshEnabled ?? true,
                zOrder: bumpZ()
            )
            windows.append(card)
        }
        duplicateCounter = max(duplicateCounter, decoded.count)
    }

    // MARK: - Lightweight Disk Cache for Pinned WAILA PNGs (Zero UserDefaults Bloat + Instant Launch Render)

    private func hydratePinnedSnapshot(_ snap: InspectResult, id: String) -> InspectResult {
        guard snap.wailaImage == nil, let cachedImg = loadPinnedWailaImageCache(for: id) else {
            return snap
        }
        return InspectResult(
            x: snap.x, y: snap.y, z: snap.z, meta: snap.meta,
            name: snap.name, mod: snap.mod, category: snap.category,
            status: snap.status, statusColor: snap.statusColor,
            progress: snap.progress, progressText: snap.progressText,
            euText: snap.euText, lines: snap.lines, items: snap.items,
            wailaImage: cachedImg, wailaImageWidth: snap.wailaImageWidth,
            wailaImageHeight: snap.wailaImageHeight,
            wailaError: nil, validateId: nil, isValid: nil
        )
    }

    private func pinnedWailaCacheURL(for id: String) -> URL? {
        guard !ephemeral,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("WailaPinned", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = id.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        return dir.appendingPathComponent("\(safeName).b64")
    }

    private func savePinnedWailaImageCache(_ base64: String, for id: String) {
        guard let url = pinnedWailaCacheURL(for: id),
              let data = base64.data(using: .utf8) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadPinnedWailaImageCache(for id: String) -> String? {
        guard let url = pinnedWailaCacheURL(for: id),
              let data = try? Data(contentsOf: url),
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else { return nil }
        return str
    }

    private func removePinnedWailaImageCache(for id: String) {
        guard let url = pinnedWailaCacheURL(for: id) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func loadPersistedPoppedDashboards() {
        guard let data = UserDefaults.standard.data(forKey: Self.poppedDashboardsPersistenceKey),
              let decoded = try? JSONDecoder().decode([PersistedPoppedDashboard].self, from: data) else {
            return
        }
        for item in decoded {
            guard index(of: item.id) == nil else { continue }
            let card = SpatialWindow(
                id: item.id,
                kind: .dashboards,
                title: item.title,
                customTitle: item.customTitle,
                baseSize: SpatialWindowKind.dashboards.baseSize,
                userScale: min(max(CGFloat(item.userScale), SpatialWindow.minScale), SpatialWindow.maxScale),
                position: item.position,
                isOpen: true,
                isMinimized: item.isMinimized,
                pinMode: item.pinMode,
                dockedTo: item.dockedTo,
                tabParentId: item.tabParentId,
                activeTabId: nil,
                pinnedInspectSnapshot: nil,
                poppedDashboardId: item.dashboardId,
                validationError: nil,
                zOrder: bumpZ()
            )
            windows.append(card)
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

private extension CGFloat {
    func roundedToStep(_ step: CGFloat) -> CGFloat {
        (self / step).rounded() * step
    }
}
