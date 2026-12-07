import Foundation
import CoreGraphics
import simd

/// Ground-up `@MainActor` Spatial Window Manager facade (`WMStore`).
///
/// Architectural Contract:
/// - Main Settings & Control Panel live in the native visionOS XROS 2D `WindowGroup` (`WMControlHubView`).
/// - Everything spawned from it (WAILA, Alerts, Custom GUIs, Environment, unlimited pop-outs,
///   duplicated windows, locked live-updating WAILA cards, status bar strips, 3D pins) lives here.
/// - All mutations record immutable `WMLayoutSnapshot`s for deterministic **Undo / Redo**,
///   **Preset Saving/Loading/Renaming**, and **Atomic Session Persistence**.
/// - Continuous 90 Hz drag/resize transforms bypass `@Published` via `livePositions` / `liveScales`.
@MainActor
final class WMStore: ObservableObject {

    // MARK: - Published Reactive State

    @Published private(set) var windows: [WMWindow] = []
    @Published private(set) var lockGroups: [WMLockGroup] = []
    @Published private(set) var activeMode: WMViewMode = .tabletop
    @Published private(set) var globalUIScale: CGFloat = 1.0
    @Published private(set) var areAllHidden: Bool = false
    /// When true, resizing a docked window scales its docked siblings in unison (#2). Defaults to `false` so 3D cards resize independently!
    @Published var syncDockedResize: Bool = false
    /// Soft-delete / action Undo toast banner shown briefly after destructive confirmations (#3).
    @Published private(set) var recentToast: WMToastNotice? = nil
    /// True when visible floating windows exceed Apple HIG's comfortable `±38°` primary FoV (#6).
    @Published private(set) var exceedsComfortableFov: Bool = false
    /// Callback fired by the 1:1 Space safety escape hatch to re-summon the native XROS Control Hub (#5).
    var onSummonControlHub: (() -> Void)?
    /// Callback fired by the 1:1 Space safety escape hatch to return to Tabletop (#5).
    var onExitImmersiveToTabletop: (() -> Void)?
    @Published private(set) var presets: [WMPreset] = []
    @Published private(set) var activeSnapPreview: WMSnapCandidate? = nil
    @Published private(set) var draggingWindowId: String? = nil
    @Published private(set) var resizingWindowId: String? = nil
    /// Set once when a snapped child breaks away mid-drag so its former Master immediately drops Master status without waiting for release.
    @Published private(set) var activeBreakawayChildId: String? = nil
    @Published private(set) var canUndo: Bool = false
    @Published private(set) var canRedo: Bool = false
    @Published private(set) var undoLabel: String? = nil
    @Published private(set) var redoLabel: String? = nil

    /// Monotonic version bumped only on structural/layout changes so `WMRig.sync` stays 0.00 ms at rest.
    private(set) var layoutVersion: Int = 1

    // MARK: - 90 Hz Non-Published Live Gesture State

    var livePositions: [String: SIMD3<Float>] = [:]
    var liveScales: [String: CGFloat] = [:]
    /// Live independent `(baseWidthPt, baseHeightPt)` target during 90 Hz corner resize (committed once on `.onEnded`).
    var liveSizesPt: [String: CGSize] = [:]
    /// Non-uniform `(scaleX, scaleY)` GPU multiplier applied to `ViewAttachmentEntity` during 90 Hz resize (zero mid-drag texture thrash!).
    var liveScaleXY: [String: SIMD2<Float>] = [:]
    var liveSnapPreview: WMSnapCandidate? = nil

    // MARK: - Callbacks

    var onPrimaryWindowClosed: ((WMWindowKind) -> Void)?
    var onWorkspaceAnchorChanged: ((WMViewMode, SIMD3<Float>) -> Void)?
    var onRecenterWorkspace: (() -> Void)?
    var onEnterImmersiveFromTabletop: (() -> Void)?

    // MARK: - Subsystems & Internal State

    let imageCache: WMImageCache
    private let persistence: WMPersistence?
    private let history = WMHistoryStack(maxDepth: 60)

    private var modeSnapshots: [WMViewMode: WMLayoutSnapshot] = [:]
    private var workspaceAnchors: [WMViewMode: SIMD3<Float>] = [
        .tabletop: WMLayoutEngine.defaultTabletopAnchor,
        .immersive: WMLayoutEngine.defaultImmersiveAnchor
    ]
    private var nextZOrder: Int = 10
    private var instanceCounter: Int = 0
    private var livePollCursor: Int = 0

    // Active drag / resize gesture state
    private var gestureBeforeSnapshot: WMLayoutSnapshot? = nil
    private var dragStartPositions: [String: SIMD3<Float>] = [:]
    private var dragMovedClusterIds: Set<String> = []
    private var dragWasDockedChild: Bool = false
    private var dragDidBreakaway: Bool = false
    private var resizeCorner: WMResizeCorner = .bottomRight
    private var resizeStartScale: CGFloat = 1.0
    private var resizeStartBaseSizePt: CGSize = .zero
    private var resizeStartPos: SIMD3<Float> = .zero
    private var resizeStartHalfSize: SIMD2<Float> = .zero

    // MARK: - Initialization

    init(ephemeral: Bool = false, persistence: WMPersistence? = nil, imageCache: WMImageCache? = nil) {
        self.imageCache = imageCache ?? .shared
        self.persistence = ephemeral ? nil : (persistence ?? WMPersistence())

        if !ephemeral, let loaded = self.persistence?.load() {
            restoreFromPersistedState(loaded)
        } else {
            windows = Self.makeDefaultSingletonWindows(for: .tabletop)
        }
        // Cold-launch Tabletop invariant: app ALWAYS launches in Shared-Space TabletopVolume, so activate `.tabletop` before first render!
        if activeMode != .tabletop {
            modeSnapshots[activeMode] = captureSnapshot()
            activeMode = .tabletop
            if let snap = modeSnapshots[.tabletop] {
                applySnapshot(snap)
            } else {
                windows = Self.makeDefaultSingletonWindows(for: .tabletop)
                lockGroups = []
                areAllHidden = false
            }
            ensureBuiltInSingletons(for: .tabletop)
        }
        if let idx = windows.firstIndex(where: { $0.id == WMWindowKind.tabletop.id }) {
            windows[idx].isOpen = true
            windows[idx].isMinimized = false
        }
        // Cold-launch Tabletop visibility invariant: never boot with an invisible hidden workspace.
        areAllHidden = false
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        syncHistoryFlags()
    }

    private static func makeDefaultSingletonWindows(for mode: WMViewMode) -> [WMWindow] {
        WMWindowKind.builtInSpawnables.enumerated().map { idx, kind in
            WMWindow(
                id: kind.id,
                kind: kind,
                title: kind.defaultTitle,
                customName: nil,
                baseWidthPt: Double(kind.defaultSizePt.width),
                baseHeightPt: Double(kind.defaultSizePt.height),
                userScale: 1.0,
                positionVec: WMVEC3(kind.defaultSpawnPosition(for: mode)),
                isOpen: (mode == .tabletop && kind == .tabletop),
                isMinimized: false,
                presentation: .floating,
                dock: nil,
                lockGroupId: nil,
                payload: .live,
                zOrder: idx + 1,
                isPopOutInstance: false
            )
        }
    }

    /// Ensures newly introduced built-in singletons (such as Option A `.tabletop`) exist even when
    /// upgrading from an older persisted `wm_state_v2.json`.
    private func ensureBuiltInSingletons(for mode: WMViewMode) {
        var added = false
        for (idx, kind) in WMWindowKind.builtInSpawnables.enumerated() {
            if !windows.contains(where: { $0.id == kind.id }) {
                windows.insert(
                    WMWindow(
                        id: kind.id,
                        kind: kind,
                        title: kind.defaultTitle,
                        customName: nil,
                        baseWidthPt: Double(kind.defaultSizePt.width),
                        baseHeightPt: Double(kind.defaultSizePt.height),
                        userScale: 1.0,
                        positionVec: WMVEC3(kind.defaultSpawnPosition(for: mode)),
                        isOpen: (mode == .tabletop && kind == .tabletop),
                        isMinimized: false,
                        presentation: .floating,
                        dock: nil,
                        lockGroupId: nil,
                        payload: .live,
                        zOrder: idx + 1,
                        isPopOutInstance: false
                    ),
                    at: min(idx, windows.count)
                )
                added = true
            }
        }
        if added {
            WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: mode)
        }
    }

    // MARK: - Queries

    func window(id: String) -> WMWindow? {
        windows.first { $0.id == id }
    }

    func primaryWindow(kind: WMWindowKind) -> WMWindow? {
        windows.first { $0.id == kind.id }
    }

    var visibleWindows: [WMWindow] {
        guard !areAllHidden else { return [] }
        return windows.filter { win in
            guard win.isVisibleInSpace else { return false }
            if activeMode == .immersive && win.kind == .tabletop { return false }
            return true
        }
    }

    var openWindows: [WMWindow] {
        windows.filter { win in
            guard win.isOpen else { return false }
            if activeMode == .immersive && win.kind == .tabletop { return false }
            return true
        }
    }

    var minimizedWindows: [WMWindow] {
        windows.filter { win in
            guard win.isOpen && win.isMinimized else { return false }
            if activeMode == .immersive && win.kind == .tabletop { return false }
            return true
        }
    }

    var lockedWailaWindows: [WMWindow] {
        windows.filter { $0.isOpen && $0.payload.isLockedWaila }
    }

    var hasStatusBarWindows: Bool {
        guard !areAllHidden else { return false }
        return windows.contains { win in
            guard win.isVisibleInSpace && win.presentation == .statusBar else { return false }
            if activeMode == .immersive && win.kind == .tabletop { return false }
            return true
        }
    }

    func currentPosition(for win: WMWindow) -> SIMD3<Float> {
        livePositions[win.id] ?? win.position
    }

    func currentScale(for win: WMWindow) -> CGFloat {
        liveScales[win.id] ?? CGFloat(win.userScale)
    }

    func effectiveScale(for win: WMWindow) -> CGFloat {
        win.presentation == .statusBar ? 1.0 : currentScale(for: win) * globalUIScale
    }

    // MARK: - Mode Switching & Orbiting Workspace Anchors

    func defaultWorkspaceAnchor(for mode: WMViewMode) -> SIMD3<Float> {
        mode == .tabletop ? WMLayoutEngine.defaultTabletopAnchor : WMLayoutEngine.defaultImmersiveAnchor
    }

    func workspaceAnchor(for mode: WMViewMode) -> SIMD3<Float> {
        workspaceAnchors[mode] ?? defaultWorkspaceAnchor(for: mode)
    }

    func setWorkspaceAnchor(_ anchor: SIMD3<Float>, for mode: WMViewMode, recordUndo: Bool = false, notify: Bool = false) {
        if recordUndo && mode == activeMode {
            recordUndoPoint("Orbit Workspace")
        }
        workspaceAnchors[mode] = anchor
        if notify {
            onWorkspaceAnchorChanged?(mode, anchor)
        }
        bumpAndPersist()
    }

    func resetWorkspaceAnchor(for mode: WMViewMode) {
        setWorkspaceAnchor(defaultWorkspaceAnchor(for: mode), for: mode, recordUndo: true, notify: true)
    }

    func setActiveMode(_ nextMode: WMViewMode) {
        guard nextMode != activeMode else { return }
        cancelActiveGesture()
        modeSnapshots[activeMode] = captureSnapshot()
        activeMode = nextMode
        if let saved = modeSnapshots[nextMode] {
            applySnapshot(saved)
        } else {
            enforceTabletopHiddenInImmersive()
            pruneEmptyLockGroups()
            WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: nextMode)
        }
        ensureBuiltInSingletons(for: nextMode)
        if nextMode == .tabletop {
            forceTabletopSingletonVisible()
        } else {
            enforceTabletopHiddenInImmersive()
        }
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: nextMode)
        history.clear()
        syncHistoryFlags()
        bumpAndPersist()
    }

    /// Cold-launch & scene-mount guarantee for `TabletopVolume`:
    /// Even if the last session exited in `.immersive` (persisting `activeMode = .immersive` and `tabletop.isOpen = false`),
    /// calling this in BOTH `DioramaView.make:` and `.onAppear` guarantees the 3D Tabletop stage mounts immediately on frame 1!
    func ensureTabletopStageActive() {
        var mutated = false
        if activeMode != .tabletop {
            setActiveMode(.tabletop)
            mutated = true
        } else {
            ensureBuiltInSingletons(for: .tabletop)
        }
        if areAllHidden {
            areAllHidden = false
            mutated = true
        }
        if forceTabletopSingletonVisible() {
            mutated = true
        }
        if mutated {
            WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: .tabletop)
            bumpAndPersist()
        }
    }

    @discardableResult
    private func forceTabletopSingletonVisible() -> Bool {
        var changed = false
        if let idx = windows.firstIndex(where: { $0.id == WMWindowKind.tabletop.id }) {
            if !windows[idx].isOpen { windows[idx].isOpen = true; changed = true }
            if windows[idx].isMinimized { windows[idx].isMinimized = false; changed = true }
            if windows[idx].presentation != .floating { windows[idx].presentation = .floating; changed = true }
        }
        return changed
    }

    private func enforceTabletopHiddenInImmersive() {
        guard activeMode == .immersive else { return }
        let tabletopIds = Set(windows.filter { $0.kind == .tabletop }.map(\.id))
        guard !tabletopIds.isEmpty else { return }
        for i in windows.indices {
            if tabletopIds.contains(windows[i].id) {
                windows[i].isOpen = false
                windows[i].isMinimized = false
                windows[i].presentation = .floating
                windows[i].dock = nil
                windows[i].lockGroupId = nil
            } else if let pid = windows[i].dock?.parentId, tabletopIds.contains(pid) {
                windows[i].dock = nil
            }
        }
        pruneEmptyLockGroups()
    }

    func setSyncDockedResize(_ enabled: Bool) {
        guard syncDockedResize != enabled else { return }
        syncDockedResize = enabled
        bumpAndPersist()
    }

    /// Syncs the active mode's UI layout (windows, lock groups, UI scale, hidden flag, synced resize)
    /// over to the other viewing mode (`tabletop` ↔ `immersive`) while preserving the target mode's
    /// own workspace orbit anchor and clamping positions safely to target mode bounds.
    func syncUIsAcrossModes() {
        let targetMode: WMViewMode = (activeMode == .tabletop) ? .immersive : .tabletop
        var syncedWindows = windows.map { win -> WMWindow in
            var copy = win
            if copy.kind == .tabletop {
                // Tabletop 3D diorama only lives in Tabletop mode; 1:1 Space renders worldRoot at full scale.
                copy.isOpen = (targetMode == .tabletop)
                if targetMode == .immersive {
                    copy.isMinimized = false
                    copy.presentation = .floating
                    copy.dock = nil
                    copy.lockGroupId = nil
                }
            }
            if copy.presentation == .floating {
                let half = copy.halfSizeMeters(globalScale: globalUIScale)
                copy.position = WMLayoutEngine.clampPosition(copy.position, halfSize: half, mode: targetMode)
            }
            return copy
        }
        if targetMode == .immersive {
            // Undock any children that were docked to the tabletop stage when syncing into 1:1 Space
            let tabletopIds = Set(syncedWindows.filter { $0.kind == .tabletop }.map(\.id))
            for i in syncedWindows.indices {
                if let pid = syncedWindows[i].dock?.parentId, tabletopIds.contains(pid) {
                    syncedWindows[i].dock = nil
                }
            }
        }
        var syncedGroups = lockGroups
        Self.pruneEmptyLockGroups(in: &syncedWindows, lockGroups: &syncedGroups, mode: targetMode)
        WMLayoutEngine.resolveDockedLayout(&syncedWindows, globalScale: globalUIScale, clampMode: targetMode)
        WMLayoutEngine.resolveNonDockedOverlaps(
            movingClusterIds: [],
            windows: &syncedWindows,
            globalScale: globalUIScale,
            mode: targetMode
        )
        let targetAnchor = workspaceAnchor(for: targetMode)
        modeSnapshots[targetMode] = WMLayoutSnapshot(
            windows: syncedWindows,
            lockGroups: syncedGroups,
            globalUIScale: Double(globalUIScale),
            areAllHidden: areAllHidden,
            syncDockedResize: syncDockedResize,
            workspaceAnchor: WMVEC3(targetAnchor)
        ).strippingInlineImageData()
        showToast("Synced UI's to \(targetMode == .tabletop ? "Tabletop" : "1:1 Space")", canUndo: false)
        bumpAndPersist()
    }

    // MARK: - Undo / Redo

    func captureSnapshot() -> WMLayoutSnapshot {
        WMLayoutSnapshot(
            windows: windows,
            lockGroups: lockGroups,
            globalUIScale: Double(globalUIScale),
            areAllHidden: areAllHidden,
            syncDockedResize: syncDockedResize,
            workspaceAnchor: WMVEC3(workspaceAnchor(for: activeMode))
        )
    }

    private func recordUndoPoint(_ label: String) {
        history.record(label: label, before: captureSnapshot())
        syncHistoryFlags()
    }

    @discardableResult
    func undo() -> Bool {
        cancelActiveGesture()
        guard let restored = history.undo(current: captureSnapshot()) else { return false }
        applySnapshot(restored)
        onWorkspaceAnchorChanged?(activeMode, restored.workspaceAnchor.simd)
        syncHistoryFlags()
        bumpAndPersist()
        return true
    }

    @discardableResult
    func redo() -> Bool {
        cancelActiveGesture()
        guard let restored = history.redo(current: captureSnapshot()) else { return false }
        applySnapshot(restored)
        onWorkspaceAnchorChanged?(activeMode, restored.workspaceAnchor.simd)
        syncHistoryFlags()
        bumpAndPersist()
        return true
    }

    private func applySnapshot(_ snap: WMLayoutSnapshot) {
        cancelActiveGesture()
        let clean = Self.sanitizedSnapshot(snap, for: activeMode)
        windows = clean.windows
        lockGroups = clean.lockGroups
        globalUIScale = min(max(CGFloat(clean.globalUIScale), 0.70), 1.75)
        areAllHidden = clean.areAllHidden
        syncDockedResize = clean.syncDockedResize
        workspaceAnchors[activeMode] = clean.workspaceAnchor.simd
        nextZOrder = max(nextZOrder, (windows.map(\.zOrder).max() ?? 0) + 1)
        enforceTabletopHiddenInImmersive()
        pruneEmptyLockGroups()
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        exceedsComfortableFov = WMLayoutEngine.exceedsComfortableFov(windows: windows, globalScale: globalUIScale)
    }

    func showToast(_ message: String, canUndo: Bool = true) {
        let notice = WMToastNotice(id: UUID().uuidString, message: message, canUndo: canUndo)
        recentToast = notice
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.recentToast?.id == notice.id {
                self?.recentToast = nil
            }
        }
    }

    func dismissToast() {
        recentToast = nil
    }

    private func syncHistoryFlags() {
        canUndo = history.canUndo
        canRedo = history.canRedo
        undoLabel = history.undoLabel
        redoLabel = history.redoLabel
    }

    // MARK: - Lifecycle: Open, Close, Toggle, Minimize, Restore, Focus, Hide All / Show All

    @discardableResult
    func open(_ kind: WMWindowKind) -> WMWindow {
        if activeMode == .immersive && kind == .tabletop {
            if let existing = primaryWindow(kind: .tabletop) {
                return existing
            }
            return Self.makeDefaultSingletonWindows(for: .immersive).first(where: { $0.kind == .tabletop })!
        }
        recordUndoPoint("Open \(kind.shortTitle)")
        if let idx = index(of: kind.id) {
            let wasClosed = !windows[idx].isOpen
            windows[idx].isOpen = true
            windows[idx].isMinimized = false
            if wasClosed {
                windows[idx].presentation = .floating
                windows[idx].lockGroupId = nil
                windows[idx].dock = nil
                let half = windows[idx].halfSizeMeters(globalScale: globalUIScale)
                windows[idx].position = WMLayoutEngine.clampPosition(windows[idx].position, halfSize: half, mode: activeMode)
            }
            windows[idx].zOrder = bumpZ()
            if areAllHidden { areAllHidden = false }
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: [windows[idx].id],
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
            bumpAndPersist()
            return windows[idx]
        }
        return popOut(kind: kind, title: kind.defaultTitle, payload: .live, recordUndo: false)
    }

    /// Spawns an unlimited independent pop-out spatial window.
    @discardableResult
    func popOut(
        kind: WMWindowKind,
        title: String? = nil,
        customName: String? = nil,
        payload: WMWindowPayload = .live,
        presentation: WMPresentationMode = .floating,
        near position: SIMD3<Float>? = nil,
        sizePt: CGSize? = nil,
        recordUndo: Bool = true
    ) -> WMWindow {
        if kind == .tabletop {
            if activeMode == .immersive {
                if let existing = primaryWindow(kind: .tabletop) {
                    return existing
                }
                return Self.makeDefaultSingletonWindows(for: .immersive).first(where: { $0.kind == .tabletop })!
            }
            if let existing = primaryWindow(kind: .tabletop) {
                return existing.isOpen ? existing : open(.tabletop)
            }
        }
        if recordUndo {
            recordUndoPoint("Pop Out \(title ?? kind.shortTitle)")
        }
        instanceCounter += 1
        let id = "pop.\(kind.id).\(instanceCounter).\(UUID().uuidString.prefix(6))"
        let baseSize = sizePt ?? kind.defaultSizePt
        let stagger = Float((instanceCounter % 5) - 2) * 0.055
        var spawnPos = position ?? (kind.defaultSpawnPosition(for: activeMode) + SIMD3<Float>(stagger, -abs(stagger) * 0.5, 0.02))

        var newWin = WMWindow(
            id: id,
            kind: kind,
            title: title ?? kind.defaultTitle,
            customName: customName,
            baseWidthPt: Double(baseSize.width),
            baseHeightPt: Double(baseSize.height),
            userScale: 1.0,
            positionVec: WMVEC3(spawnPos),
            isOpen: true,
            isMinimized: false,
            presentation: presentation,
            dock: nil,
            lockGroupId: nil,
            payload: payload,
            zOrder: bumpZ(),
            isPopOutInstance: true
        )
        if presentation == .floating {
            spawnPos = WMLayoutEngine.clampPosition(
                spawnPos,
                halfSize: newWin.halfSizeMeters(globalScale: globalUIScale),
                mode: activeMode
            )
            newWin.position = spawnPos
        }
        windows.append(newWin)
        if areAllHidden { areAllHidden = false }

        if presentation == .floating {
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: [newWin.id],
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
        }
        bumpAndPersist()
        return window(id: newWin.id) ?? newWin
    }

    func close(id: String) {
        guard let idx = index(of: id) else { return }
        let target = windows[idx]
        if !target.isPopOutInstance && !target.isOpen {
            return
        }
        if draggingWindowId == id || resizingWindowId == id || dragMovedClusterIds.contains(id) {
            cancelActiveGesture()
        }
        recordUndoPoint("Close \(target.displayTitle)")

        // Detach any docked children so closing a parent never orphans them offscreen.
        for i in windows.indices where windows[i].dock?.parentId == id {
            windows[i].dock = nil
        }

        if target.isPopOutInstance {
            // Keep cached PNG in WMImageCache (LRU-bounded) so Undo restores locked WAILA cards with their crisp tooltip intact!
            windows.remove(at: idx)
            showToast("Deleted \"\(target.displayTitle)\"", canUndo: true)
        } else {
            windows[idx].isOpen = false
            windows[idx].isMinimized = false
            windows[idx].presentation = .floating
            windows[idx].dock = nil
            windows[idx].lockGroupId = nil
            onPrimaryWindowClosed?(target.kind)
        }
        pruneEmptyLockGroups()
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        bumpAndPersist()
    }

    func close(_ kind: WMWindowKind) {
        close(id: kind.id)
    }

    func toggle(_ kind: WMWindowKind) {
        if activeMode == .immersive && kind == .tabletop { return }
        guard let win = primaryWindow(kind: kind) else {
            _ = open(kind)
            return
        }
        if win.isOpen && !win.isMinimized {
            close(id: win.id)
        } else {
            _ = open(kind)
        }
    }

    func minimize(id: String) {
        guard let idx = index(of: id), windows[idx].isOpen, !windows[idx].isMinimized else { return }
        if draggingWindowId == id || resizingWindowId == id || dragMovedClusterIds.contains(id) {
            cancelActiveGesture()
        }
        recordUndoPoint("Minimize \(windows[idx].displayTitle)")
        for i in windows.indices where windows[i].dock?.parentId == id {
            windows[i].dock = nil
        }
        windows[idx].dock = nil
        windows[idx].isMinimized = true
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        bumpAndPersist()
    }

    func restore(id: String) {
        guard let idx = index(of: id) else { return }
        if activeMode == .immersive && windows[idx].kind == .tabletop { return }
        recordUndoPoint("Restore \(windows[idx].displayTitle)")
        windows[idx].isOpen = true
        windows[idx].isMinimized = false
        windows[idx].zOrder = bumpZ()
        if areAllHidden { areAllHidden = false }
        if windows[idx].presentation == .floating {
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: [id],
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
        }
        bumpAndPersist()
    }

    func focus(id: String, persist: Bool = true) {
        guard let idx = index(of: id) else { return }
        if activeMode == .immersive && windows[idx].kind == .tabletop { return }
        var didMutate = false
        if windows[idx].isMinimized {
            windows[idx].isMinimized = false
            didMutate = true
        }
        if areAllHidden {
            areAllHidden = false
            didMutate = true
        }
        let maxZ = windows.map(\.zOrder).max() ?? 0
        if windows[idx].zOrder < maxZ {
            windows[idx].zOrder = bumpZ()
            didMutate = true
        }
        if didMutate {
            if persist {
                bumpAndPersist()
            } else {
                markDirty()
            }
        }
    }

    func hideAll() {
        guard !areAllHidden else { return }
        recordUndoPoint("Hide All")
        areAllHidden = true
        bumpAndPersist()
    }

    func showAll() {
        guard areAllHidden else { return }
        recordUndoPoint("Show All")
        areAllHidden = false
        bumpAndPersist()
    }

    func toggleHideAll() {
        if areAllHidden { showAll() } else { hideAll() }
    }

    // MARK: - Custom Naming & Window Duplication

    func renameWindow(id: String, name: String) {
        guard let idx = index(of: id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String? = trimmed.isEmpty ? nil : trimmed
        guard windows[idx].customName != normalized else { return }
        recordUndoPoint("Rename Window")
        windows[idx].customName = normalized
        bumpAndPersist()
    }

    /// Duplicates ANY spatial panel (WAILA, Alerts, Environment, Custom GUI, or pop-out) — forbids `.tabletop` (single 3D stage).
    @discardableResult
    func duplicateWindow(id: String) -> WMWindow? {
        guard let source = window(id: id), source.kind != .tabletop else { return nil }
        recordUndoPoint("Duplicate \(source.displayTitle)")

        var nextPayload = source.payload
        if case .lockedWaila(let snap, let live, let err, let oldKey, let dim) = source.payload {
            let newKey = "waila_dup_\(UUID().uuidString.prefix(8))"
            if let oldKey, let existingImg = imageCache.image(forKey: oldKey), let png = existingImg.pngData() {
                imageCache.store(pngData: png, forKey: newKey)
            }
            nextPayload = .lockedWaila(snapshot: snap, isLiveAutoUpdate: live, validationError: err, cachedImageKey: newKey, dim: dim)
        } else if case .live = source.payload {
            nextPayload = .duplicated(originId: source.id)
        }

        let offset = SIMD3<Float>(source.widthMeters(globalScale: globalUIScale) * 0.55 + 0.05, -0.04, 0.02)
        return popOut(
            kind: source.kind,
            title: "\(source.displayTitle) Copy",
            customName: nil,
            payload: nextPayload,
            presentation: .floating,
            near: source.position + offset,
            sizePt: source.baseSize,
            recordUndo: false
        )
    }

    // MARK: - "Duplicate and Lock" WAILA + Live Auto-Updates + PNG Cache

    @discardableResult
    func duplicateAndLockWaila(
        result: InspectResult,
        presentation: WMPresentationMode = .floating,
        liveAutoUpdate: Bool = true,
        dim: Int32? = nil
    ) -> WMWindow {
        recordUndoPoint("Duplicate & Lock \(result.name)")
        let cacheKey = "waila_\(result.x)_\(result.y)_\(result.z)_\(UUID().uuidString.prefix(6))"
        if let b64 = result.wailaImage, !b64.isEmpty {
            imageCache.store(base64: b64, forKey: cacheKey)
        }

        let stripped = WMWindowPayload.stripInlineImage(result)
        let payload: WMWindowPayload = .lockedWaila(
            snapshot: stripped,
            isLiveAutoUpdate: liveAutoUpdate,
            validationError: nil,
            cachedImageKey: cacheKey,
            dim: dim
        )
        let baseAnchor = primaryWindow(kind: .waila)?.position ?? WMWindowKind.waila.defaultSpawnPosition(for: activeMode)
        return popOut(
            kind: .waila,
            title: result.name,
            customName: nil,
            payload: payload,
            presentation: presentation,
            near: baseAnchor + SIMD3<Float>(0.08, -0.06, 0.02),
            sizePt: WMWindowKind.waila.defaultSizePt,
            recordUndo: false
        )
    }

    func toggleLiveAutoUpdate(id: String) {
        guard let idx = index(of: id),
              case .lockedWaila(let snap, let isLive, let err, let key, let dim) = windows[idx].payload else { return }
        recordUndoPoint(isLive ? "Freeze Live Updates" : "Enable Live Updates")
        windows[idx].payload = .lockedWaila(
            snapshot: snap,
            isLiveAutoUpdate: !isLive,
            validationError: err,
            cachedImageKey: key,
            dim: dim
        )
        bumpAndPersist()
    }

    /// Updates locked WAILA windows with fresh telemetry & PNG image.
    /// - When `result.validateId != nil`, strictly targets ONLY `windows[i].id == result.validateId`.
    /// - Frozen cards (`!isLive`) reject `validateId == nil` and on matching `validateId` update ONLY `validationError`.
    /// - Invalid responses (`result.isValid == false`) NEVER overwrite `snapshot`/`title`/PNG (only `validationError`).
    /// - Lightweight `category == "validate"` responses preserve all existing snapshot metadata and only store PNG + clear `validationError`.
    func applyLiveWailaUpdate(_ result: InspectResult) {
        var changed = false
        for i in windows.indices {
            guard case .lockedWaila(let snap, let isLive, _, let key, let cardDim) = windows[i].payload else { continue }
            if let targetId = result.validateId {
                guard windows[i].id == targetId else { continue }
            } else {
                guard isLive, snap.x == result.x, snap.y == result.y, snap.z == result.z else { continue }
            }

            let resolvedKey = key ?? "waila_\(snap.x)_\(snap.y)_\(snap.z)_\(windows[i].id)"

            // Frozen card with matching validateId: update ONLY validationError (never touch snapshot/title/PNG).
            if !isLive {
                let validationErr: String? = (result.isValid == false)
                    ? (result.wailaError ?? "Target block changed or removed")
                    : nil
                windows[i].payload = .lockedWaila(
                    snapshot: snap,
                    isLiveAutoUpdate: false,
                    validationError: validationErr,
                    cachedImageKey: resolvedKey,
                    dim: cardDim
                )
                changed = true
                continue
            }

            // Live card receiving an invalid result: preserve existing snapshot, title, and cached PNG; only set validationError.
            if result.isValid == false {
                let validationErr = result.wailaError ?? "Target block changed or removed"
                windows[i].payload = .lockedWaila(
                    snapshot: snap,
                    isLiveAutoUpdate: true,
                    validationError: validationErr,
                    cachedImageKey: resolvedKey,
                    dim: cardDim
                )
                changed = true
                continue
            }

            if let b64 = result.wailaImage, !b64.isEmpty {
                imageCache.store(base64: b64, forKey: resolvedKey)
            }

            // Lightweight validate ack: preserve ALL rich existing snapshot metadata, only store PNG + clear validationError.
            if result.category.caseInsensitiveCompare("validate") == .orderedSame {
                windows[i].payload = .lockedWaila(
                    snapshot: snap,
                    isLiveAutoUpdate: true,
                    validationError: nil,
                    cachedImageKey: resolvedKey,
                    dim: cardDim
                )
                changed = true
                continue
            }

            // Preserve existing fallback status/EU/progress text when a lightweight validation ack returns empty fields.
            let mergedSnap: InspectResult = {
                let stripped = WMWindowPayload.stripInlineImage(result)
                if stripped.euText.isEmpty && stripped.progressText.isEmpty && (!snap.euText.isEmpty || !snap.progressText.isEmpty) {
                    return InspectResult(
                        x: stripped.x, y: stripped.y, z: stripped.z, meta: stripped.meta,
                        name: stripped.name.isEmpty ? snap.name : stripped.name,
                        mod: stripped.mod.isEmpty ? snap.mod : stripped.mod,
                        category: stripped.category.isEmpty ? snap.category : stripped.category,
                        status: stripped.status == "Valid" ? snap.status : stripped.status,
                        statusColor: stripped.statusColor,
                        progress: stripped.progress >= 0 ? stripped.progress : snap.progress,
                        progressText: stripped.progressText.isEmpty ? snap.progressText : stripped.progressText,
                        euText: stripped.euText.isEmpty ? snap.euText : stripped.euText,
                        lines: stripped.lines.isEmpty ? snap.lines : stripped.lines,
                        items: stripped.items.isEmpty ? snap.items : stripped.items,
                        wailaImage: nil, wailaImageWidth: stripped.wailaImageWidth, wailaImageHeight: stripped.wailaImageHeight,
                        wailaError: stripped.wailaError, validateId: stripped.validateId, isValid: stripped.isValid
                    )
                }
                return stripped
            }()
            windows[i].payload = .lockedWaila(
                snapshot: mergedSnap,
                isLiveAutoUpdate: true,
                validationError: nil,
                cachedImageKey: resolvedKey,
                dim: cardDim
            )
            if !mergedSnap.name.isEmpty {
                windows[i].title = mergedSnap.name
            }
            changed = true
        }
        if changed {
            markDirty()
        }
    }

    func eligibleLiveWailaWindows(forDim currentDim: Int32? = nil) -> [WMWindow] {
        guard !areAllHidden else { return [] }
        return windows.filter { win in
            guard win.isOpen, !win.isMinimized,
                  case .lockedWaila(_, let isLive, _, _, let cardDim) = win.payload,
                  isLive else { return false }
            if let currentDim, let cardDim, cardDim != currentDim {
                return false
            }
            return true
        }
    }

    /// Round-robin live WAILA poller (called on a gentle cadence from the active scene) for visible locked cards with `isLiveAutoUpdate`.
    func pollNextLiveWaila(using bridge: BridgeClient) {
        pollNextLiveWaila(using: bridge, currentDim: nil)
    }

    func pollNextLiveWaila(using bridge: BridgeClient, currentDim: Int32?) {
        guard bridge.isConnected, !areAllHidden else { return }
        let eligible = eligibleLiveWailaWindows(forDim: currentDim)
        guard !eligible.isEmpty else { return }
        let target = eligible[livePollCursor % eligible.count]
        livePollCursor &+= 1
        guard case .lockedWaila(let snap, _, let validationErr, let key, let cardDim) = target.payload else { return }
        let hasCachedImg = key.flatMap { imageCache.image(forKey: $0) } != nil
        bridge.sendValidateRequest(
            validateId: target.id,
            x: snap.x,
            y: snap.y,
            z: snap.z,
            expectedName: snap.name,
            liveRefresh: validationErr == nil && hasCachedImg,
            dim: cardDim
        )
    }

    func eligibleLockedWailaWindowsForValidation(forDim currentDim: Int32? = nil) -> [WMWindow] {
        lockedWailaWindows.filter { win in
            guard case .lockedWaila(_, _, _, _, let cardDim) = win.payload else { return false }
            if let currentDim, let cardDim, cardDim != currentDim {
                return false
            }
            return true
        }
    }

    func validateLockedWindows(using bridge: BridgeClient, currentDim: Int32? = nil) {
        guard bridge.isConnected else { return }
        for win in eligibleLockedWailaWindowsForValidation(forDim: currentDim) {
            guard case .lockedWaila(let snap, _, _, _, let cardDim) = win.payload else { continue }
            bridge.sendValidateRequest(
                validateId: win.id,
                x: snap.x,
                y: snap.y,
                z: snap.z,
                expectedName: snap.name,
                liveRefresh: false,
                dim: cardDim
            )
        }
    }

    // MARK: - Pop-Out Custom Dashboard

    @discardableResult
    func popOutDashboard(_ spec: CustomDashboardSpec) -> WMWindow {
        if let existingIdx = windows.firstIndex(where: { $0.payload.dashboardId == spec.id && $0.isOpen }) {
            let needsRestore = windows[existingIdx].isMinimized || windows[existingIdx].presentation == .statusBar || areAllHidden
            if needsRestore {
                recordUndoPoint("Focus \(windows[existingIdx].displayTitle)")
                windows[existingIdx].isMinimized = false
                let transitioningToFloating = (windows[existingIdx].presentation != .floating)
                if windows[existingIdx].presentation == .statusBar {
                    windows[existingIdx].presentation = .floating
                }
                if areAllHidden { areAllHidden = false }
                windows[existingIdx].zOrder = bumpZ()
                if transitioningToFloating && windows[existingIdx].presentation == .floating {
                    let half = windows[existingIdx].halfSizeMeters(globalScale: globalUIScale)
                    windows[existingIdx].position = WMLayoutEngine.clampPosition(
                        windows[existingIdx].position,
                        halfSize: half,
                        mode: activeMode
                    )
                    WMLayoutEngine.resolveNonDockedOverlaps(
                        movingClusterIds: [windows[existingIdx].id],
                        windows: &windows,
                        globalScale: globalUIScale,
                        mode: activeMode
                    )
                }
                bumpAndPersist()
            } else {
                focus(id: windows[existingIdx].id)
            }
            return windows[existingIdx]
        }
        return popOut(
            kind: .dashboards,
            title: spec.title,
            payload: .poppedDashboard(dashboardId: spec.id),
            sizePt: WMWindowKind.dashboards.defaultSizePt
        )
    }

    func syncDashboardTitleAcrossModes(dashboardId: String, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var changed = false
        for i in windows.indices where windows[i].payload.dashboardId == dashboardId {
            windows[i].title = trimmed
            windows[i].customName = nil
            changed = true
        }
        for mode in WMViewMode.allCases {
            if var snap = modeSnapshots[mode] {
                var snapChanged = false
                for i in snap.windows.indices where snap.windows[i].payload.dashboardId == dashboardId {
                    snap.windows[i].title = trimmed
                    snap.windows[i].customName = nil
                    snapChanged = true
                }
                if snapChanged {
                    modeSnapshots[mode] = snap
                    changed = true
                }
            }
        }
        if changed { bumpAndPersist() }
    }

    func closeDashboardWindowsAcrossModes(dashboardId: String) {
        let boundIds = windows.filter { $0.payload.dashboardId == dashboardId }.map(\.id)
        for wid in boundIds {
            close(id: wid)
        }
        var inactiveChanged = false
        for mode in WMViewMode.allCases where mode != activeMode {
            if var snap = modeSnapshots[mode] {
                let removedIds = Set(snap.windows.filter { $0.payload.dashboardId == dashboardId }.map(\.id))
                guard !removedIds.isEmpty else { continue }
                snap.windows.removeAll { removedIds.contains($0.id) }
                for i in snap.windows.indices {
                    if let pid = snap.windows[i].dock?.parentId, removedIds.contains(pid) {
                        snap.windows[i].dock = nil
                    }
                }
                Self.pruneEmptyLockGroups(in: &snap.windows, lockGroups: &snap.lockGroups, mode: mode)
                WMLayoutEngine.resolveDockedLayout(&snap.windows, globalScale: CGFloat(snap.globalUIScale), clampMode: mode)
                modeSnapshots[mode] = snap
                inactiveChanged = true
            }
        }
        if inactiveChanged {
            bumpAndPersist()
        }
    }

    // MARK: - Presentation Modes (Floating 3D Card / Compact Lazy-Follow Status Bar)

    func setPresentation(id: String, mode: WMPresentationMode) {
        guard let idx = index(of: id), windows[idx].presentation != mode else { return }
        if activeMode == .immersive && windows[idx].kind == .tabletop {
            return
        }
        if draggingWindowId == id || resizingWindowId == id || dragMovedClusterIds.contains(id) {
            cancelActiveGesture()
        }
        recordUndoPoint("Set \(mode.label) Mode")
        if mode != .floating {
            windows[idx].dock = nil
            windows[idx].lockGroupId = nil
            for i in windows.indices where windows[i].dock?.parentId == id {
                windows[i].dock = nil
            }
        }
        windows[idx].presentation = mode
        if mode == .floating {
            let half = windows[idx].halfSizeMeters(globalScale: globalUIScale)
            windows[idx].position = WMLayoutEngine.clampPosition(windows[idx].position, halfSize: half, mode: activeMode)
        }
        pruneEmptyLockGroups()
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        if mode == .floating {
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: [id],
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
        }
        bumpAndPersist()
    }

    func cyclePresentation(id: String) {
        guard let win = window(id: id) else { return }
        setPresentation(id: id, mode: win.presentation == .floating ? .statusBar : .floating)
    }

    // MARK: - Dock Hierarchy / Strict Master Queries (Master ONLY When Something Is Snapped To It!)

    private func isEligibleForActiveDock(_ win: WMWindow) -> Bool {
        guard win.isVisibleInSpace, win.presentation == .floating else { return false }
        if activeMode == .immersive && win.kind == .tabletop { return false }
        return true
    }

    private func effectiveDockParentId(of win: WMWindow) -> String? {
        guard win.id != activeBreakawayChildId else { return nil }
        return win.dock?.parentId
    }

    /// Counts ONLY visible floating snapped descendants in the dock subtree rooted at `id` (excluding `id` itself).
    /// Minimized, closed, Status-Bar, or actively broken-away windows never keep a stale Master assignment alive.
    func dockedDescendantCount(for id: String) -> Int {
        guard let root = window(id: id), isEligibleForActiveDock(root) else { return 0 }
        var visited: Set<String> = [id]
        var queue: [String] = [id]
        while let cur = queue.popLast() {
            for w in windows where isEligibleForActiveDock(w)
                && effectiveDockParentId(of: w) == cur
                && !visited.contains(w.id) {
                visited.insert(w.id)
                queue.append(w.id)
            }
        }
        return max(0, visited.count - 1)
    }

    /// True ONLY when `id` is a visible floating root window with at least one visible floating card actively snapped to it.
    /// Standalone unsnapped cards are NEVER assigned Master status.
    func isDockMaster(id: String) -> Bool {
        guard let win = window(id: id),
              isEligibleForActiveDock(win),
              effectiveDockParentId(of: win) == nil else { return false }
        return dockedDescendantCount(for: id) > 0
    }

    /// Walks up active `dock.parentId` links to find the root Master window for any snapped cluster member.
    /// Returns `nil` whenever `id` is standalone (neither snapped to a parent nor having anything snapped to it).
    func dockMasterWindow(for id: String) -> WMWindow? {
        guard var current = window(id: id), isEligibleForActiveDock(current) else { return nil }
        if effectiveDockParentId(of: current) == nil {
            return dockedDescendantCount(for: current.id) > 0 ? current : nil
        }
        var seen: Set<String> = [current.id]
        while let parentId = effectiveDockParentId(of: current),
              !seen.contains(parentId),
              let parent = window(id: parentId),
              isEligibleForActiveDock(parent) {
            seen.insert(parentId)
            current = parent
        }
        return seen.count >= 2 ? current : nil
    }

    // MARK: - Lock Groups (Visual Color + Quick Config), Position Lock (#7) & Height-Matching Snap (#2)

    func lockGroup(for id: String?) -> WMLockGroup? {
        guard let id else { return nil }
        return lockGroups.first { $0.id == id }
    }

    /// Links `ids` into a named, color-coded lock group so dragging any member moves the entire group together (#4).
    @discardableResult
    func lockWindowsTogether(_ ids: [String], name: String? = nil, color: WMGroupColor? = nil) -> WMLockGroup? {
        var seen: Set<String> = []
        let validIds = ids.filter { wid in
            guard seen.insert(wid).inserted else { return false }
            return windows.contains { $0.id == wid && $0.isOpen && $0.presentation == .floating && !(activeMode == .immersive && $0.kind == .tabletop) }
        }
        guard validIds.count >= 2 else { return nil }
        recordUndoPoint("Lock Group")
        let palette = WMGroupColor.allCases
        let groupId = "grp_\(UUID().uuidString.prefix(8))"
        let resolvedColor = color ?? palette[lockGroups.count % palette.count]
        let resolvedName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Group \(lockGroups.count + 1)"
        let group = WMLockGroup(id: groupId, name: resolvedName, color: resolvedColor)
        lockGroups.append(group)
        let idSet = Set(validIds)
        for i in windows.indices where idSet.contains(windows[i].id) {
            windows[i].lockGroupId = groupId
        }
        pruneEmptyLockGroups()
        bumpAndPersist()
        return group
    }

    func renameLockGroup(id: String, to rawName: String) {
        guard let idx = lockGroups.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, lockGroups[idx].name != trimmed else { return }
        recordUndoPoint("Rename Group")
        lockGroups[idx].name = trimmed
        bumpAndPersist()
    }

    func setLockGroupColor(id: String, color: WMGroupColor) {
        guard let idx = lockGroups.firstIndex(where: { $0.id == id }), lockGroups[idx].color != color else { return }
        recordUndoPoint("Change Group Color")
        lockGroups[idx].color = color
        bumpAndPersist()
    }

    func focusLockGroup(id: String) {
        var didChange = false
        if areAllHidden {
            areAllHidden = false
            didChange = true
        }
        for i in windows.indices where windows[i].lockGroupId == id && windows[i].isOpen {
            if windows[i].isMinimized {
                windows[i].isMinimized = false
                didChange = true
            }
            windows[i].zOrder = bumpZ()
            didChange = true
        }
        if didChange { bumpAndPersist() }
    }

    func setLockGroupMinimized(id: String, minimized: Bool) {
        let hasChange = (!minimized && areAllHidden) || windows.contains {
            $0.lockGroupId == id && $0.isOpen && $0.isMinimized != minimized
        }
        guard hasChange else { return }
        if minimized {
            let groupIds = Set(windows.filter { $0.lockGroupId == id }.map(\.id))
            if (draggingWindowId.map { groupIds.contains($0) } ?? false)
                || (resizingWindowId.map { groupIds.contains($0) } ?? false)
                || !dragMovedClusterIds.isDisjoint(with: groupIds) {
                cancelActiveGesture()
            }
        }
        recordUndoPoint(minimized ? "Minimize Group" : "Restore Group")
        if !minimized && areAllHidden { areAllHidden = false }
        for i in windows.indices where windows[i].lockGroupId == id && windows[i].isOpen {
            windows[i].isMinimized = minimized
            if !minimized { windows[i].zOrder = bumpZ() }
        }
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        bumpAndPersist()
    }

    func setLockGroupPositionLocked(id: String, locked: Bool) {
        let hasChange = windows.contains { $0.lockGroupId == id && $0.isPositionLocked != locked }
        guard hasChange else { return }
        if locked {
            let groupIds = Set(windows.filter { $0.lockGroupId == id }.map(\.id))
            if (draggingWindowId.map { groupIds.contains($0) } ?? false)
                || (resizingWindowId.map { groupIds.contains($0) } ?? false)
                || !dragMovedClusterIds.isDisjoint(with: groupIds) {
                cancelActiveGesture()
            }
        }
        recordUndoPoint(locked ? "Pin Group Positions" : "Unpin Group Positions")
        for i in windows.indices where windows[i].lockGroupId == id {
            windows[i].isPositionLocked = locked
        }
        bumpAndPersist()
    }

    func ungroupAll(id: String) {
        guard lockGroups.contains(where: { $0.id == id }) else { return }
        recordUndoPoint("Ungroup All")
        for i in windows.indices where windows[i].lockGroupId == id {
            windows[i].lockGroupId = nil
        }
        lockGroups.removeAll { $0.id == id }
        bumpAndPersist()
    }

    func unlockFromGroup(id: String) {
        guard let idx = index(of: id), windows[idx].lockGroupId != nil else { return }
        recordUndoPoint("Unlock Group")
        windows[idx].lockGroupId = nil
        pruneEmptyLockGroups()
        bumpAndPersist()
    }

    /// Toggles per-window Position & Size Lock (#7) so overlap-repulsion and accidental drags never move this window.
    func togglePositionLocked(id: String) {
        guard let idx = index(of: id) else { return }
        if !windows[idx].isPositionLocked && (draggingWindowId == id || resizingWindowId == id || dragMovedClusterIds.contains(id)) {
            cancelActiveGesture()
        }
        recordUndoPoint(windows[idx].isPositionLocked ? "Unpin Position" : "Pin Position")
        windows[idx].isPositionLocked.toggle()
        bumpAndPersist()
    }

    /// Matches a docked window's total height to its docked parent's height for flush side-by-side walls (#2)
    /// without altering its width or blowing up text scale.
    func matchDockedNeighborHeight(id: String) {
        guard let idx = index(of: id),
              !windows[idx].isPositionLocked,
              let dock = windows[idx].dock,
              let parent = window(id: dock.parentId) else { return }
        let parentTotalPt = parent.totalBaseHeightPt * CGFloat(parent.userScale)
        let childScale = max(0.25, CGFloat(windows[idx].userScale))
        let desiredBodyH = (parentTotalPt / childScale) - WMWindow.titleBarHeightPt
        recordUndoPoint("Match Neighbor Height")
        if windows[idx].kind == .tabletop {
            let childBasePt = max(120, windows[idx].totalBaseHeightPt)
            windows[idx].userScale = Double(min(max(parentTotalPt / childBasePt, WMWindow.minScale), WMWindow.maxScale))
        } else {
            windows[idx].baseHeightPt = Double(min(max(desiredBodyH, WMWindow.minBaseHeightPt), WMWindow.maxBaseHeightPt))
        }
        windows[idx].dock?.slideOffset = 0
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        WMLayoutEngine.resolveNonDockedOverlaps(
            movingClusterIds: WMLayoutEngine.collectMoveCluster(rootId: id, in: windows),
            windows: &windows,
            globalScale: globalUIScale,
            mode: activeMode
        )
        bumpAndPersist()
    }

    private static func pruneEmptyLockGroups(
        in windows: inout [WMWindow],
        lockGroups: inout [WMLockGroup],
        mode: WMViewMode
    ) {
        var counts: [String: Int] = [:]
        for w in windows {
            guard let gid = w.lockGroupId,
                  w.isOpen,
                  w.presentation == .floating,
                  !(mode == .immersive && w.kind == .tabletop) else { continue }
            counts[gid, default: 0] += 1
        }
        let validGroupIds = Set(counts.filter { $0.value >= 2 }.keys)
        lockGroups.removeAll { !validGroupIds.contains($0.id) }
        for i in windows.indices {
            if let gid = windows[i].lockGroupId {
                let eligible = windows[i].isOpen
                    && windows[i].presentation == .floating
                    && !(mode == .immersive && windows[i].kind == .tabletop)
                if !eligible || !validGroupIds.contains(gid) {
                    windows[i].lockGroupId = nil
                }
            }
        }
    }

    private func pruneEmptyLockGroups() {
        Self.pruneEmptyLockGroups(in: &windows, lockGroups: &lockGroups, mode: activeMode)
    }

    func undock(id: String) {
        guard let idx = index(of: id), windows[idx].dock != nil else { return }
        recordUndoPoint("Undock \(windows[idx].displayTitle)")
        windows[idx].dock = nil
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        bumpAndPersist()
    }

    /// Post-snap magnetic adjustment: slides a docked window cleanly along its parent seam while preventing overlap.
    func adjustDockedSlide(id: String, delta: Float) {
        guard let idx = index(of: id), !windows[idx].isPositionLocked, var dock = windows[idx].dock else { return }
        let nextSlide = min(max(dock.slideOffset + delta, -0.45), 0.45)
        guard abs(nextSlide - dock.slideOffset) > 0.0005 else { return }
        recordUndoPoint("Adjust Snap Alignment")
        dock.slideOffset = nextSlide
        windows[idx].dock = dock
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        bumpAndPersist()
    }

    // MARK: - Active Gesture Cancellation & 3D Dragging (Moves Subtrees & Locked Groups Together + Magnetic Snap)

    func cancelActiveGesture() {
        let hadActive = draggingWindowId != nil
            || resizingWindowId != nil
            || !livePositions.isEmpty
            || !liveScales.isEmpty
            || !liveSizesPt.isEmpty
            || !liveScaleXY.isEmpty
            || liveSnapPreview != nil
            || activeSnapPreview != nil
        draggingWindowId = nil
        resizingWindowId = nil
        activeBreakawayChildId = nil
        dragStartPositions.removeAll()
        dragMovedClusterIds.removeAll()
        dragWasDockedChild = false
        dragDidBreakaway = false
        livePositions.removeAll()
        liveScales.removeAll()
        liveSizesPt.removeAll()
        liveScaleXY.removeAll()
        liveSnapPreview = nil
        activeSnapPreview = nil
        gestureBeforeSnapshot = nil
        if hadActive {
            markDirty()
        }
    }

    private func dockedSubtreeIds(of rootId: String) -> Set<String> {
        var visited: Set<String> = [rootId]
        var frontier: [String] = [rootId]
        while let cur = frontier.popLast() {
            for w in windows where w.dock?.parentId == cur && visited.insert(w.id).inserted {
                frontier.append(w.id)
            }
        }
        return visited
    }

    func beginDrag(id: String) {
        guard let win = window(id: id), win.presentation == .floating, !win.isPositionLocked else { return }
        // Reject dragging if any docked descendant of `id` is position-locked (prevents self-snap cycles & locked-child teleports).
        let ownSubtree = dockedSubtreeIds(of: id)
        if ownSubtree.contains(where: { cid in cid != id && (window(id: cid)?.isPositionLocked ?? false) }) {
            return
        }

        gestureBeforeSnapshot = captureSnapshot()
        focus(id: id, persist: false)

        draggingWindowId = id
        dragWasDockedChild = (win.dock != nil)
        dragDidBreakaway = false

        var cluster = ownSubtree
        if let rootGroup = win.lockGroupId {
            for sibling in windows where sibling.id != id
                && sibling.lockGroupId == rootGroup
                && sibling.isVisibleInSpace
                && sibling.presentation == .floating {
                let siblingSubtree = dockedSubtreeIds(of: sibling.id)
                if siblingSubtree.contains(where: { window(id: $0)?.isPositionLocked ?? false }) {
                    continue
                }
                cluster.formUnion(siblingSubtree)
            }
        }
        dragMovedClusterIds = cluster

        dragStartPositions.removeAll(keepingCapacity: true)
        for cid in dragMovedClusterIds {
            if let cw = window(id: cid) {
                dragStartPositions[cid] = cw.position
                livePositions[cid] = cw.position
            }
        }
        liveSnapPreview = nil
        activeSnapPreview = nil
    }

    func updateDrag(id: String, deltaWorkspace: SIMD3<Float>) {
        guard draggingWindowId == id,
              let rootStart = dragStartPositions[id],
              let rootWin = window(id: id) else { return }

        // Convert raw 3D Cartesian workspace hand delta into exact cylindrical `(dArcX, dY, dRadialOffset)`
        // around the viewer so dragging cards at ±60°–120° tracks smoothly along the curved orbital ring!
        let orbitalDelta = WMLayoutEngine.orbitalDragDelta(startCylPos: rootStart, worldDelta: deltaWorkspace)

        if dragWasDockedChild && !dragDidBreakaway {
            if simd_length(SIMD2<Float>(orbitalDelta.x, orbitalDelta.y)) >= WMLayoutEngine.undockBreakawayMeters {
                dragDidBreakaway = true
                activeBreakawayChildId = id
            } else {
                // Allow gentle slide adjustment along the docked seam before breakaway!
                if let dock = rootWin.dock, let idx = index(of: id) {
                    let axisDelta = dock.edge.isHorizontalNeighbor ? orbitalDelta.y : orbitalDelta.x
                    var adjusted = windows
                    adjusted[idx].dock?.slideOffset = dock.slideOffset + axisDelta
                    WMLayoutEngine.resolveDockedLayout(&adjusted, globalScale: globalUIScale, clampMode: activeMode)
                    for cid in dragMovedClusterIds {
                        if let updated = adjusted.first(where: { $0.id == cid }) {
                            livePositions[cid] = updated.position
                        }
                    }
                }
                return
            }
        }

        // Clamp the entire moving cluster rigidly within `activeMode` bounds (falling back to root clamp if cluster exceeds span).
        let rootHalf = rootWin.halfSizeMeters(globalScale: globalUIScale, scaleOverride: liveScales[id], sizeOverridePt: liveSizesPt[id])
        let rootFallbackDelta = WMLayoutEngine.clampPosition(rootStart + orbitalDelta, halfSize: rootHalf, mode: activeMode) - rootStart

        var lo = SIMD3<Float>(repeating: -Float.greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: Float.greatestFiniteMagnitude)
        for cid in dragMovedClusterIds {
            guard let cw = window(id: cid), let startPos = dragStartPositions[cid] else { continue }
            let half = cw.halfSizeMeters(globalScale: globalUIScale, scaleOverride: liveScales[cid], sizeOverridePt: liveSizesPt[cid])
            let b = WMLayoutEngine.positionBounds(halfSize: half, mode: activeMode)
            lo = simd_max(lo, b.min - startPos)
            hi = simd_min(hi, b.max - startPos)
        }

        let appliedX: Float = (lo.x <= hi.x) ? min(max(orbitalDelta.x, lo.x), hi.x) : rootFallbackDelta.x
        let appliedY: Float = (lo.y <= hi.y) ? min(max(orbitalDelta.y, lo.y), hi.y) : rootFallbackDelta.y
        let appliedZ: Float = (lo.z <= hi.z) ? min(max(orbitalDelta.z, lo.z), hi.z) : rootFallbackDelta.z
        let appliedDelta = SIMD3<Float>(appliedX, appliedY, appliedZ)
        let proposedRoot = rootStart + appliedDelta

        for cid in dragMovedClusterIds {
            if let startPos = dragStartPositions[cid] {
                livePositions[cid] = startPos + appliedDelta
            }
        }

        let snapMovingIds = dragMovedClusterIds.union(dockedSubtreeIds(of: id))
        let snap = WMLayoutEngine.findSnapCandidate(
            sourceId: id,
            proposedPos: proposedRoot,
            windows: windows,
            movingClusterIds: snapMovingIds,
            globalScale: globalUIScale,
            livePositions: livePositions,
            liveScales: liveScales,
            liveSizesPt: liveSizesPt
        )
        liveSnapPreview = snap
        if activeSnapPreview?.targetId != snap?.targetId || activeSnapPreview?.edge != snap?.edge {
            activeSnapPreview = snap
        }
    }

    func endDrag(id: String) {
        guard draggingWindowId == id else { return }
        var didPersist = false
        defer {
            draggingWindowId = nil
            activeBreakawayChildId = nil
            dragStartPositions.removeAll()
            dragMovedClusterIds.removeAll()
            dragWasDockedChild = false
            dragDidBreakaway = false
            livePositions.removeAll()
            liveSnapPreview = nil
            activeSnapPreview = nil
            gestureBeforeSnapshot = nil
            if !didPersist {
                markDirty()
            }
        }

        let before = gestureBeforeSnapshot
        let snap = liveSnapPreview

        if dragWasDockedChild && !dragDidBreakaway, let idx = index(of: id), let livePos = livePositions[id] {
            // Committed an in-place docked slide adjustment without undocking.
            if let dock = windows[idx].dock, let parent = window(id: dock.parentId) {
                let newSlide = dock.edge.isHorizontalNeighbor
                    ? (livePos.y - parent.position.y)
                    : (livePos.x - parent.position.x)
                guard abs(newSlide - dock.slideOffset) > 0.001 else { return }
                if let before { history.record(label: "Adjust Docked Slide", before: before) }
                windows[idx].dock?.slideOffset = newSlide
                WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
                syncHistoryFlags()
                bumpAndPersist()
                didPersist = true
            }
            return
        }

        let movedDist: Float = {
            if let s = dragStartPositions[id], let e = livePositions[id] {
                return simd_length(e - s)
            }
            return 0
        }()
        if snap == nil && !dragDidBreakaway && movedDist < 0.001 {
            return
        }

        if let before {
            history.record(label: snap != nil ? "Snap Window" : "Move Window", before: before)
        }

        if dragDidBreakaway, let idx = index(of: id) {
            windows[idx].dock = nil
        }

        for cid in dragMovedClusterIds {
            if let idx = index(of: cid), let lp = livePositions[cid] {
                windows[idx].position = lp
            }
        }

        if let snap, let idx = index(of: id) {
            let deltaToSnap = snap.snappedPosition - windows[idx].position
            windows[idx].dock = WMDockAttachment(parentId: snap.targetId, edge: snap.edge, slideOffset: snap.slideOffset)
            for cid in dragMovedClusterIds {
                if let cIdx = index(of: cid) {
                    windows[cIdx].position += deltaToSnap
                }
            }
            WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        } else {
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: dragMovedClusterIds,
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
        }

        syncHistoryFlags()
        bumpAndPersist()
        didPersist = true
    }

    // MARK: - Independent Width × Height 3D Corner Resizing (90 Hz GPU Stretch -> Single Commit on Release)

    func beginResize(id: String, corner: WMResizeCorner = .bottomRight) {
        guard let win = window(id: id), win.presentation == .floating, !win.isPositionLocked else { return }
        gestureBeforeSnapshot = captureSnapshot()
        focus(id: id, persist: false)

        resizingWindowId = id
        resizeCorner = corner
        resizeStartScale = CGFloat(win.userScale)
        resizeStartBaseSizePt = win.baseSize
        resizeStartPos = win.position
        resizeStartHalfSize = win.halfSizeMeters(globalScale: globalUIScale)
        liveScales[id] = resizeStartScale
        liveSizesPt[id] = resizeStartBaseSizePt
        liveScaleXY[id] = SIMD2<Float>(1.0, 1.0)
        livePositions[id] = resizeStartPos
    }

    func updateResize(id: String, deltaWorkspace: SIMD3<Float>) {
        guard resizingWindowId == id, let win = window(id: id) else { return }
        let localDelta = WMLayoutEngine.localPlaneResizeDelta(cardCylPos: resizeStartPos, worldDelta: deltaWorkspace)
        let signedX = (resizeCorner == .bottomRight) ? localDelta.x : -localDelta.x
        let signedY = -localDelta.y

        if win.kind == .tabletop {
            // 3D Hologram Tabletop stage scales uniformly via `userScale`.
            let baseW = max(0.08, Float(win.displayBaseWidthPt * globalUIScale) / WMWindow.pointsPerMeter)
            let baseH = max(0.08, Float(win.totalBaseHeightPt * globalUIScale) / WMWindow.pointsPerMeter)
            let scaleDelta = CGFloat((signedX / baseW + signedY / baseH) * 0.5)
            let clampedScale = min(max(resizeStartScale + scaleDelta, WMWindow.minScale), WMWindow.maxScale)
            liveScales[id] = clampedScale
            liveScaleXY[id] = SIMD2<Float>(1.0, 1.0)
            let newHalf = win.halfSizeMeters(globalScale: globalUIScale, scaleOverride: clampedScale)
            let radial = min(max(WMLayoutEngine.orbitRadiusMeters - resizeStartPos.z, 0.72), 2.35)
            let dx = (newHalf.x - resizeStartHalfSize.x) * (resizeCorner == .bottomRight ? 1.0 : -1.0) * (WMLayoutEngine.orbitRadiusMeters / radial)
            let dy = -(newHalf.y - resizeStartHalfSize.y)
            livePositions[id] = WMLayoutEngine.clampPosition(
                resizeStartPos + SIMD3<Float>(dx, dy, 0),
                halfSize: newHalf,
                mode: activeMode
            )
            return
        }

        // Independent W × H resize for 3D spatial cards: stretch on GPU during 90 Hz drag, commit SwiftUI size once on release!
        let effScale = max(0.25, Float(win.userScale) * Float(globalUIScale))
        let ptPerMeter = WMWindow.pointsPerMeter / effScale
        let nextW = min(
            max(resizeStartBaseSizePt.width + CGFloat(signedX * ptPerMeter), WMWindow.minBaseWidthPt),
            WMWindow.maxBaseWidthPt
        )
        let nextH = min(
            max(resizeStartBaseSizePt.height + CGFloat(signedY * ptPerMeter), WMWindow.minBaseHeightPt),
            WMWindow.maxBaseHeightPt
        )
        let nextSize = CGSize(width: nextW, height: nextH)
        liveSizesPt[id] = nextSize

        let sx = Float(nextW / max(1, win.displayBaseWidthPt))
        let sy = Float((nextH + WMWindow.titleBarHeightPt) / max(1, win.totalBaseHeightPt))
        liveScaleXY[id] = SIMD2<Float>(sx, sy)
        liveScales[id] = resizeStartScale

        let newHalf = win.halfSizeMeters(globalScale: globalUIScale, sizeOverridePt: nextSize)
        if win.dock == nil {
            let radial = min(max(WMLayoutEngine.orbitRadiusMeters - resizeStartPos.z, 0.72), 2.35)
            let dx = (newHalf.x - resizeStartHalfSize.x) * (resizeCorner == .bottomRight ? 1.0 : -1.0) * (WMLayoutEngine.orbitRadiusMeters / radial)
            let dy = -(newHalf.y - resizeStartHalfSize.y)
            livePositions[id] = WMLayoutEngine.clampPosition(
                resizeStartPos + SIMD3<Float>(dx, dy, 0),
                halfSize: newHalf,
                mode: activeMode
            )
        }

        // Live-reflow any snapped cluster members at 90 Hz so adjacent snapped cards glide smoothly out of the way!
        let clusterRootId = dockMasterWindow(for: id)?.id ?? id
        let clusterIds = dockedSubtreeIds(of: clusterRootId)
        if clusterIds.count > 1 {
            var preview = windows
            if let rootIdx = preview.firstIndex(where: { $0.id == clusterRootId }),
               let liveRootPos = livePositions[clusterRootId] {
                preview[rootIdx].position = liveRootPos
            }
            WMLayoutEngine.resolveDockedLayout(
                &preview,
                globalScale: globalUIScale,
                clampMode: activeMode,
                liveSizesPt: liveSizesPt
            )
            for cid in clusterIds {
                if let updated = preview.first(where: { $0.id == cid }) {
                    livePositions[cid] = updated.position
                }
            }
        }
    }

    func endResize(id: String) {
        guard resizingWindowId == id else { return }
        var didPersist = false
        defer {
            resizingWindowId = nil
            liveScales.removeAll()
            liveSizesPt.removeAll()
            liveScaleXY.removeAll()
            livePositions.removeAll()
            gestureBeforeSnapshot = nil
            if !didPersist {
                markDirty()
            }
        }
        guard let idx = index(of: id) else { return }
        let finalPos = livePositions[id] ?? windows[idx].position

        if windows[idx].kind == .tabletop {
            let finalScale = liveScales[id] ?? CGFloat(windows[idx].userScale)
            if abs(Double(finalScale) - windows[idx].userScale) > 0.002 {
                if let before = gestureBeforeSnapshot {
                    history.record(label: "Resize \(windows[idx].displayTitle)", before: before)
                }
                windows[idx].userScale = Double(finalScale)
                if windows[idx].dock == nil {
                    windows[idx].position = finalPos
                }
                let clusterRootId = dockMasterWindow(for: id)?.id ?? id
                WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
                WMLayoutEngine.resolveNonDockedOverlaps(
                    movingClusterIds: WMLayoutEngine.collectMoveCluster(rootId: clusterRootId, in: windows),
                    windows: &windows,
                    globalScale: globalUIScale,
                    mode: activeMode
                )
                syncHistoryFlags()
                bumpAndPersist()
                didPersist = true
            }
            return
        }

        let finalSize = liveSizesPt[id] ?? windows[idx].baseSize
        let widthChanged = abs(Double(finalSize.width) - windows[idx].baseWidthPt) > 0.5
        let heightChanged = abs(Double(finalSize.height) - windows[idx].baseHeightPt) > 0.5

        if widthChanged || heightChanged {
            if let before = gestureBeforeSnapshot {
                history.record(label: "Resize \(windows[idx].displayTitle)", before: before)
            }
            let heightRatio = Double(finalSize.height) / max(windows[idx].baseHeightPt, 60.0)
            windows[idx].baseWidthPt = Double(finalSize.width)
            windows[idx].baseHeightPt = Double(finalSize.height)
            if windows[idx].dock == nil {
                windows[idx].position = finalPos
            }
            let clusterRootId = dockMasterWindow(for: id)?.id ?? id
            // Optional opt-in synchronized cluster height scaling when `syncDockedResize` is explicitly enabled.
            if syncDockedResize && heightChanged {
                let cluster = WMLayoutEngine.collectMoveCluster(rootId: clusterRootId, in: windows)
                for i in windows.indices where i != idx
                    && cluster.contains(windows[i].id)
                    && !windows[i].isPositionLocked
                    && windows[i].kind != .tabletop {
                    let nextH = min(
                        max(windows[i].baseHeightPt * heightRatio, Double(WMWindow.minBaseHeightPt)),
                        Double(WMWindow.maxBaseHeightPt)
                    )
                    windows[i].baseHeightPt = nextH
                }
            }
            WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: WMLayoutEngine.collectMoveCluster(rootId: clusterRootId, in: windows),
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
            syncHistoryFlags()
            bumpAndPersist()
            didPersist = true
        }
    }

    func setGlobalUIScale(_ scale: CGFloat) {
        let clamped = min(max((scale * 20).rounded() / 20, 0.70), 1.75)
        guard abs(clamped - globalUIScale) > 0.001 else { return }
        recordUndoPoint("UI Scale \(Int(round(clamped * 100)))%")
        let ratio = Float(clamped / max(globalUIScale, 0.01))
        globalUIScale = clamped

        for i in windows.indices where !windows[i].isPositionLocked {
            if windows[i].dock != nil {
                windows[i].dock?.slideOffset *= ratio
            } else if windows[i].presentation == .floating {
                let scaled = SIMD3<Float>(windows[i].position.x * ratio, windows[i].position.y * ratio, windows[i].position.z)
                windows[i].position = WMLayoutEngine.clampPosition(
                    scaled,
                    halfSize: windows[i].halfSizeMeters(globalScale: globalUIScale),
                    mode: activeMode
                )
            }
        }
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        for win in windows where win.isVisibleInSpace && win.presentation == .floating && win.dock == nil {
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: WMLayoutEngine.collectMoveCluster(rootId: win.id, in: windows),
                windows: &windows,
                globalScale: globalUIScale,
                mode: activeMode
            )
        }
        bumpAndPersist()
    }

    func adjustGlobalUIScale(delta: CGFloat) {
        setGlobalUIScale(globalUIScale + delta)
    }

    // MARK: - Auto-Tidy Arc / Stacking

    func autoTidy(style: WMArrangeStyle = .curvedArc) {
        cancelActiveGesture()
        let hasMovableFloating = windows.contains { $0.isVisibleInSpace && $0.presentation == .floating && !$0.isPositionLocked }
        guard hasMovableFloating else { return }
        recordUndoPoint("Auto-Tidy \(style.label)")
        WMLayoutEngine.applyAutoTidy(
            style: style,
            windows: &windows,
            globalScale: globalUIScale,
            mode: activeMode
        )
        bumpAndPersist()
    }

    // MARK: - Presets (Save, Load, Rename, Delete)

    @discardableResult
    func savePreset(named rawName: String) -> WMPreset {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? "Preset \(presets.count + 1)" : trimmed
        let now = Date()
        let snap = captureSnapshot().strippingInlineImageData()

        if let existingIdx = presets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame && $0.mode == activeMode }) {
            presets[existingIdx].updatedAt = now
            presets[existingIdx].snapshot = snap
            bumpAndPersist()
            return presets[existingIdx]
        }

        let preset = WMPreset(
            id: "preset_\(UUID().uuidString.prefix(8))",
            name: name,
            mode: activeMode,
            createdAt: now,
            updatedAt: now,
            snapshot: snap
        )
        presets.insert(preset, at: 0)
        bumpAndPersist()
        return preset
    }

    @discardableResult
    func loadPreset(id: String) -> Bool {
        guard let preset = presets.first(where: { $0.id == id }) else { return false }
        cancelActiveGesture()
        recordUndoPoint("Load Preset \(preset.name)")
        var safeSnap = Self.sanitizedSnapshot(preset.snapshot, for: activeMode)
        if preset.mode != activeMode {
            // Preserve current mode's workspace anchor and adapt windows safely so cross-mode presets never clip!
            safeSnap.workspaceAnchor = WMVEC3(workspaceAnchor(for: activeMode))
            let gScale = CGFloat(safeSnap.globalUIScale)
            let tabletopIds = Set(safeSnap.windows.filter { $0.kind == .tabletop }.map(\.id))
            for i in safeSnap.windows.indices {
                if safeSnap.windows[i].kind == .tabletop {
                    safeSnap.windows[i].isOpen = (activeMode == .tabletop)
                    if activeMode == .immersive {
                        safeSnap.windows[i].isMinimized = false
                        safeSnap.windows[i].presentation = .floating
                        safeSnap.windows[i].dock = nil
                        safeSnap.windows[i].lockGroupId = nil
                    }
                } else if activeMode == .immersive, let pid = safeSnap.windows[i].dock?.parentId, tabletopIds.contains(pid) {
                    safeSnap.windows[i].dock = nil
                }
                if safeSnap.windows[i].presentation == .floating {
                    let half = safeSnap.windows[i].halfSizeMeters(globalScale: gScale)
                    safeSnap.windows[i].position = WMLayoutEngine.clampPosition(
                        safeSnap.windows[i].position,
                        halfSize: half,
                        mode: activeMode
                    )
                }
            }
            Self.pruneEmptyLockGroups(in: &safeSnap.windows, lockGroups: &safeSnap.lockGroups, mode: activeMode)
            WMLayoutEngine.resolveDockedLayout(&safeSnap.windows, globalScale: gScale, clampMode: activeMode)
            WMLayoutEngine.resolveNonDockedOverlaps(
                movingClusterIds: [],
                windows: &safeSnap.windows,
                globalScale: gScale,
                mode: activeMode
            )
        }
        applySnapshot(safeSnap)
        areAllHidden = false
        ensureBuiltInSingletons(for: activeMode)
        if activeMode == .tabletop {
            forceTabletopSingletonVisible()
        } else {
            enforceTabletopHiddenInImmersive()
        }
        WMLayoutEngine.resolveDockedLayout(&windows, globalScale: globalUIScale, clampMode: activeMode)
        onWorkspaceAnchorChanged?(activeMode, safeSnap.workspaceAnchor.simd)
        bumpAndPersist()
        return true
    }

    func renamePreset(id: String, to rawName: String) {
        guard let idx = presets.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, presets[idx].name != trimmed else { return }
        presets[idx].name = trimmed
        presets[idx].updatedAt = Date()
        bumpAndPersist()
    }

    func deletePreset(id: String) {
        guard let target = presets.first(where: { $0.id == id }) else { return }
        presets.removeAll { $0.id == id }
        showToast("Deleted preset \"\(target.name)\"", canUndo: false)
        bumpAndPersist()
    }

    // MARK: - Persistence & Helpers

    private static func sanitizedWindows(_ raw: [WMWindow], mode: WMViewMode) -> [WMWindow] {
        var seen: Set<String> = []
        var result: [WMWindow] = []
        result.reserveCapacity(raw.count)
        for var win in raw {
            guard seen.insert(win.id).inserted else { continue }
            let defSize = win.kind.defaultSizePt
            if !win.baseWidthPt.isFinite || win.baseWidthPt <= 0 {
                win.baseWidthPt = Double(defSize.width)
            } else {
                win.baseWidthPt = min(max(win.baseWidthPt, 120.0), 2048.0)
            }
            if !win.baseHeightPt.isFinite || win.baseHeightPt <= 0 {
                win.baseHeightPt = Double(defSize.height)
            } else {
                win.baseHeightPt = min(max(win.baseHeightPt, 80.0), 2048.0)
            }
            if !win.userScale.isFinite {
                win.userScale = 1.0
            } else {
                win.userScale = min(max(win.userScale, Double(WMWindow.minScale)), Double(WMWindow.maxScale))
            }
            let p = win.positionVec
            if !p.x.isFinite || !p.y.isFinite || !p.z.isFinite {
                win.positionVec = WMVEC3(win.kind.defaultSpawnPosition(for: mode))
            }
            result.append(win)
        }
        return result
    }

    private static func sanitizedSnapshot(_ snap: WMLayoutSnapshot, for mode: WMViewMode) -> WMLayoutSnapshot {
        var copy = snap
        copy.windows = sanitizedWindows(snap.windows, mode: mode)
        if !copy.globalUIScale.isFinite {
            copy.globalUIScale = 1.0
        } else {
            copy.globalUIScale = min(max(copy.globalUIScale, 0.70), 1.75)
        }
        let a = copy.workspaceAnchor
        if !a.x.isFinite || !a.y.isFinite || !a.z.isFinite {
            copy.workspaceAnchor = WMVEC3(mode == .tabletop ? WMLayoutEngine.defaultTabletopAnchor : WMLayoutEngine.defaultImmersiveAnchor)
        }
        return copy
    }

    private func restoreFromPersistedState(_ state: WMPersistedStateV2) {
        activeMode = state.activeMode
        let needsV3Migration = state.schemaVersion < WMPersistedStateV2.currentSchemaVersion
        presets = state.presets.map { preset in
            var copy = preset
            copy.snapshot = Self.sanitizedSnapshot(preset.snapshot, for: preset.mode)
            if needsV3Migration && copy.mode == .tabletop && copy.snapshot.workspaceAnchor.simd.z > 0.08 {
                copy.snapshot.workspaceAnchor = WMVEC3(WMLayoutEngine.defaultTabletopAnchor)
            }
            return copy
        }
        for (rawMode, snap) in state.modeSnapshots {
            if let mode = WMViewMode(rawValue: rawMode) {
                var migratedSnap = Self.sanitizedSnapshot(snap, for: mode)
                if mode == .tabletop && (needsV3Migration || migratedSnap.workspaceAnchor.simd.z < -0.30 || migratedSnap.workspaceAnchor.simd.z > 0.36) {
                    // Schema v3 migration: align Tabletop anchor & non-overlapping volume bounds (1.64 × 1.08 × 1.00 m)
                    migratedSnap.workspaceAnchor = WMVEC3(WMLayoutEngine.defaultTabletopAnchor)
                    let gScale = CGFloat(migratedSnap.globalUIScale)
                    for i in migratedSnap.windows.indices {
                        if migratedSnap.windows[i].kind == .tabletop {
                            migratedSnap.windows[i].baseWidthPt = Double(WMWindowKind.tabletop.defaultSizePt.width)
                            migratedSnap.windows[i].baseHeightPt = Double(WMWindowKind.tabletop.defaultSizePt.height)
                            if migratedSnap.windows[i].dock == nil {
                                migratedSnap.windows[i].position = WMWindowKind.tabletop.defaultSpawnPosition(for: .tabletop)
                            }
                        } else if migratedSnap.windows[i].dock == nil {
                            let p = migratedSnap.windows[i].position
                            if (migratedSnap.windows[i].kind == .dashboards && abs(p.x) < 0.15 && abs(p.y - 0.24) < 0.08)
                                || abs(p.x) > 0.50 {
                                migratedSnap.windows[i].position = migratedSnap.windows[i].kind.defaultSpawnPosition(for: .tabletop)
                            }
                        }
                        if migratedSnap.windows[i].presentation == .floating {
                            let half = migratedSnap.windows[i].halfSizeMeters(globalScale: gScale)
                            migratedSnap.windows[i].position = WMLayoutEngine.clampPosition(
                                migratedSnap.windows[i].position,
                                halfSize: half,
                                mode: .tabletop
                            )
                        }
                    }
                    WMLayoutEngine.resolveDockedLayout(&migratedSnap.windows, globalScale: gScale, clampMode: .tabletop)
                    WMLayoutEngine.resolveNonDockedOverlaps(
                        movingClusterIds: [],
                        windows: &migratedSnap.windows,
                        globalScale: gScale,
                        mode: .tabletop
                    )
                }
                modeSnapshots[mode] = migratedSnap
                workspaceAnchors[mode] = migratedSnap.workspaceAnchor.simd
            }
        }
        if let activeSnap = modeSnapshots[activeMode] {
            applySnapshot(activeSnap)
        } else {
            windows = Self.makeDefaultSingletonWindows(for: activeMode)
        }
        ensureBuiltInSingletons(for: activeMode)
    }

    private func bumpAndPersist() {
        markDirty()
        exceedsComfortableFov = WMLayoutEngine.exceedsComfortableFov(windows: windows, globalScale: globalUIScale)
        modeSnapshots[activeMode] = captureSnapshot().strippingInlineImageData()
        guard let persistence else { return }
        var serializedModes: [String: WMLayoutSnapshot] = [:]
        for (mode, snap) in modeSnapshots {
            serializedModes[mode.rawValue] = snap
        }
        let doc = WMPersistedStateV2(
            schemaVersion: WMPersistedStateV2.currentSchemaVersion,
            activeMode: activeMode,
            modeSnapshots: serializedModes,
            presets: presets
        )
        persistence.save(doc)
    }

    private func markDirty() {
        layoutVersion &+= 1
    }

    private func index(of id: String) -> Int? {
        windows.firstIndex { $0.id == id }
    }

    private func bumpZ() -> Int {
        nextZOrder += 1
        return nextZOrder
    }
}
