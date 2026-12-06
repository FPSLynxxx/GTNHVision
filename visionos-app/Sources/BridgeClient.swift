import Foundation
import Combine
import UIKit

@MainActor
final class BridgeClient: ObservableObject {
    @Published var hostAddress: String = "192.168.1.99:8765" {
        didSet { UserDefaults.standard.set(hostAddress, forKey: "gtnh.bridge.hostAddress") }
    }
    @Published var isConnected: Bool = false
    @Published var isConnecting: Bool = false
    @Published var isReconnecting: Bool = false
    @Published var autoReconnectEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(autoReconnectEnabled, forKey: "gtnh.bridge.autoReconnect")
            if !autoReconnectEnabled {
                reconnectTask?.cancel()
                reconnectTask = nil
                if isReconnecting { isReconnecting = false }
                if !isConnected && !isConnecting {
                    statusText = "Disconnected"
                }
            }
        }
    }
    @Published var statusText: String = "Disconnected"
    @Published var worldName: String = "GTNH Vision"
    /// Non-published live telemetry snapshot so 1 Hz ticks never force full RealityView body re-evaluations!
    var telemetry: TelemetryTick?
    @Published var tpsDisplay: Float = 20.0
    @Published var msptDisplay: Float = 12.0
    @Published var dimensionName: String = "Overworld"
    /// Callback fired on every 1 Hz telemetry tick so Custom GUI Builder graphs/widgets sample live metrics & poll assigned blocks.
    var onTelemetryTick: ((TelemetryTick) -> Void)?
    /// Callback fired when live metrics arrive for explicitly user-assigned Custom GUI blocks.
    var onWidgetPollResult: (([AssignedBlockMetric]) -> Void)?

    let sceneManager = SceneManager()
    let profiler = PerfProfiler()
    var onInspectResult: ((InspectResult) -> Void)?
    var onValidateResult: ((InspectResult) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    /// Tier C: Triggered when a test/soak bridge sends `0x09 {"runSelfTest":true}`.
    var onSelfTestRequested: (() -> Void)?

    init() {
        let ud = UserDefaults.standard
        if let savedHost = ud.string(forKey: "gtnh.bridge.hostAddress"), !savedHost.isEmpty {
            hostAddress = savedHost
        }
        if ud.object(forKey: "gtnh.bridge.autoReconnect") != nil {
            autoReconnectEnabled = ud.bool(forKey: "gtnh.bridge.autoReconnect")
        }
        profiler.configure { [weak self] snap in
            self?.sendClientPerf(snap)
        }
    }

    private var wsTask: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var userRequestedDisconnect: Bool = false
    private var connectionGen: UInt64 = 0
    private let jsonDecoder = JSONDecoder()
    private static let runSelfTestMarker = Data("\"runSelfTest\"".utf8)
    private static let widgetPollMarker = Data("\"widgetPoll\"".utf8)
    /// True between an inspect request and its cancellation; the bridge streams tooltip updates meanwhile.
    private var isInspectStreamActive = false
    /// Debounced hands-free Crosshair WAILA auto-sync state for Virtual-Monitor Companion Mode.
    private var lastAutoInspectedCrosshair: SIMD3<Int32>? = nil
    private var crosshairDebounceTask: Task<Void, Never>? = nil
    /// Dedicated FIFO background decode queue prevents spawning 300+ simultaneous detached tasks on initial burst!
    private let wireDecodeQueue = DispatchQueue(label: "com.picode.gtnhvision.wireDecode", qos: .userInitiated)
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func connect() {
        userRequestedDisconnect = false
        reconnectAttempt = 0
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
        startConnection(isRetry: false)
    }

    /// Connects only when idle; never cancels an in-flight handshake/retry or overrides an explicit user Disconnect.
    func connectIfIdle() {
        guard !isConnected && !isConnecting && !isReconnecting && !userRequestedDisconnect else { return }
        connect()
    }

    /// Normalizes user-entered host strings (`192.168.1.99:8765`, `ws://...`, `wss://...`, trailing `/ws` or `/`) into a WebSocket URL.
    static func normalizeWebSocketURL(from rawHost: String) -> URL? {
        var cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("ws://") {
            cleaned = String(cleaned.dropFirst(5))
        } else if cleaned.lowercased().hasPrefix("wss://") {
            cleaned = String(cleaned.dropFirst(6))
        }
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        if cleaned.lowercased().hasSuffix("/ws") {
            cleaned = String(cleaned.dropLast(3))
        }
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty,
              !cleaned.hasPrefix("/"),
              !cleaned.contains(where: { $0.isWhitespace }),
              let url = URL(string: "ws://\(cleaned)/ws"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Exponential backoff delay in seconds: 2s -> 4s -> 8s -> 15s cap.
    static func reconnectDelaySeconds(attempt: Int) -> Int {
        let clampedAttempt = max(1, attempt)
        return min(15, 1 << min(clampedAttempt, 4))
    }

    private func startConnection(isRetry: Bool) {
        teardownSocket(markManualDisconnect: false)
        connectionGen &+= 1
        let gen = connectionGen
        sceneManager.clearWorld()
        sceneManager.resetWorldOriginLock()
        guard let url = Self.normalizeWebSocketURL(from: hostAddress) else {
            statusText = "Invalid host"
            isConnecting = false
            isReconnecting = false
            return
        }
        isConnecting = true
        statusText = isRetry ? "Reconnecting…" : "Connecting..."
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024 * 1024 // Allow large texture atlas PNG
        wsTask = task
        task.resume()

        receiveLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop(task: task, gen: gen)
        }
    }

    func disconnect() {
        teardownSocket(markManualDisconnect: true)
    }

    private func teardownSocket(markManualDisconnect: Bool) {
        if markManualDisconnect {
            userRequestedDisconnect = true
            reconnectAttempt = 0
            reconnectTask?.cancel()
            reconnectTask = nil
            isReconnecting = false
        }
        connectionGen &+= 1
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        crosshairDebounceTask?.cancel()
        crosshairDebounceTask = nil
        lastAutoInspectedCrosshair = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        let wasConnected = isConnected
        if isConnected { isConnected = false }
        if isConnecting { isConnecting = false }
        if markManualDisconnect {
            statusText = "Disconnected"
        }
        isInspectStreamActive = false
        if wasConnected {
            onDisconnected?()
        }
    }

    private func scheduleAutoReconnect() {
        guard autoReconnectEnabled && !userRequestedDisconnect else {
            isReconnecting = false
            return
        }
        reconnectAttempt += 1
        // Exponential backoff: 2s -> 4s -> 8s -> 15s cap (seamless recovery when restarting GTNH or switching saves!)
        let delaySec = Self.reconnectDelaySeconds(attempt: reconnectAttempt)
        isReconnecting = true
        statusText = "Reconnecting in \(delaySec)s…"
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled, let self, !self.userRequestedDisconnect, self.autoReconnectEnabled, !self.isConnected else {
                return
            }
            self.startConnection(isRetry: true)
        }
    }

    func sendCameraFocus(
        dim: Int32,
        x: Float,
        y: Float,
        z: Float,
        immersive: Bool,
        nearRadius: UInt8,
        dhFlags: UInt8
    ) {
        guard let wsTask, isConnected else { return }
        let target = sceneManager.resolvedCameraFocusTarget(fallbackX: x, fallbackY: y, fallbackZ: z)
        let frame = WireDecoder.encodeCameraFocus(
            dim: dim,
            x: target.x,
            y: target.y,
            z: target.z,
            immersive: immersive,
            nearRadius: nearRadius,
            dhFlags: dhFlags,
            useBaseAnchor: target.useBaseAnchor
        )
        wsTask.send(.data(frame)) { _ in }
    }

    func sendCameraFocus(dim: Int32, x: Float, y: Float, z: Float, immersive: Bool, nearRadius: UInt8, dhEnabled: Bool) {
        let flags: UInt8 = dhEnabled ? sceneManager.activeDhWireFlags(immersive: immersive) : 0
        sendCameraFocus(dim: dim, x: x, y: y, z: z, immersive: immersive, nearRadius: nearRadius, dhFlags: flags)
    }

    /// Sends `0x07 CAMERA_FOCUS` using the active SceneManager space mode, dimension, near radius, and DH state.
    func sendActiveCameraFocus() {
        let activeImm = sceneManager.isImmersiveOpen && !sceneManager.isMixedTabletopMode
        sendCameraFocus(
            dim: sceneManager.currentDimension,
            x: 0,
            y: 65,
            z: 0,
            immersive: activeImm,
            nearRadius: UInt8(clamping: sceneManager.nearChunkRadius),
            dhEnabled: activeImm && sceneManager.dhLodEnabled
        )
    }

    func sendClientPerf(_ snapshot: ClientPerfSnapshot) {
        guard let wsTask, isConnected,
              let frame = WireDecoder.encodeClientPerf(snapshot) else { return }
        wsTask.send(.data(frame)) { _ in }
    }

    func sendInspectRequest(fx: Float, fy: Float, fz: Float, dim: Int32 = 0) {
        guard let wsTask, isConnected,
              let frame = WireDecoder.encodeInspectRequest(dim: dim, fx: fx, fy: fy, fz: fz) else { return }
        wsTask.send(.data(frame)) { _ in }
        isInspectStreamActive = true
    }

    func sendValidateRequest(validateId: String, x: Int, y: Int, z: Int, expectedName: String, liveRefresh: Bool = false, dim: Int32? = nil) {
        guard let wsTask, isConnected,
              let frame = WireDecoder.encodeValidateRequest(
                validateId: validateId, x: x, y: y, z: z, expectedName: expectedName, liveRefresh: liveRefresh, dim: dim
              ) else { return }
        wsTask.send(.data(frame)) { _ in }
    }

    /// Polls live metrics ONLY for the exact `(x, y, z, dim?)` coordinates explicitly assigned by the user in Custom GUIs.
    func sendWidgetPoll(coords: [(x: Int, y: Int, z: Int, dim: Int32?)]) {
        guard let wsTask, isConnected, !coords.isEmpty else { return }
        let arrays: [[Int]] = coords.prefix(64).map { c in
            if let d = c.dim {
                return [c.x, c.y, c.z, Int(d)]
            }
            return [c.x, c.y, c.z]
        }
        guard let json = try? JSONSerialization.data(withJSONObject: ["pollBlocks": arrays]) else { return }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.inspectRequest.rawValue)
        var len = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(json)
        wsTask.send(.data(frame)) { _ in }
    }

    func sendWidgetPoll(coords: [(x: Int, y: Int, z: Int)]) {
        sendWidgetPoll(coords: coords.map { ($0.x, $0.y, $0.z, nil) })
    }

    /// Tier C: Sends structured on-device M2 self-test pass/fail report back over `0x0A`.
    func sendSelfTestReport(_ report: SelfTestReport) {
        guard let wsTask, isConnected,
              let json = try? JSONEncoder().encode(report) else { return }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.clientPerf.rawValue)
        var len = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(json)
        wsTask.send(.data(frame)) { _ in }
    }

    /// Stops the live tooltip stream and clears the inspected block. Replacing the target uses `sendInspectRequest` instead.
    func dismissInspector() {
        crosshairDebounceTask?.cancel()
        crosshairDebounceTask = nil
        if isInspectStreamActive {
            isInspectStreamActive = false
            if let wsTask, isConnected {
                wsTask.send(.data(WireDecoder.encodeInspectCancel())) { _ in }
            }
        }
        if sceneManager.inspectedBlock != nil {
            sceneManager.setInspectedBlock(nil)
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask, gen: UInt64) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard self.wsTask === task, self.connectionGen == gen else { break }
                if !isConnected {
                    reconnectAttempt = 0
                    isConnecting = false
                    isReconnecting = false
                    reconnectTask?.cancel()
                    reconnectTask = nil
                    isConnected = true
                    statusText = "Connected"
                    onConnected?()
                }
                if case .data(let data) = message {
                    handleBinaryFrame(data, gen: gen)
                }
            } catch {
                if !Task.isCancelled, self.wsTask === task, self.connectionGen == gen {
                    connectionGen &+= 1
                    task.cancel(with: .abnormalClosure, reason: nil)
                    wsTask = nil
                    receiveLoopTask = nil
                    crosshairDebounceTask?.cancel()
                    crosshairDebounceTask = nil
                    lastAutoInspectedCrosshair = nil
                    isInspectStreamActive = false
                    let wasConnected = isConnected
                    isConnecting = false
                    isConnected = false
                    statusText = "Disconnected (\(error.localizedDescription))"
                    if wasConnected {
                        onDisconnected?()
                    }
                    scheduleAutoReconnect()
                }
                break
            }
        }
    }

    private func handleCompanionCrosshairSync(lookBlock: SIMD3<Int32>?, dim: Int32) {
        guard sceneManager.companionCrosshairWailaSync else {
            if crosshairDebounceTask != nil || lastAutoInspectedCrosshair != nil {
                crosshairDebounceTask?.cancel()
                crosshairDebounceTask = nil
                lastAutoInspectedCrosshair = nil
            }
            return
        }
        guard let blk = lookBlock else {
            crosshairDebounceTask?.cancel()
            crosshairDebounceTask = nil
            lastAutoInspectedCrosshair = nil
            return
        }
        guard blk != lastAutoInspectedCrosshair else { return }
        lastAutoInspectedCrosshair = blk
        crosshairDebounceTask?.cancel()
        crosshairDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self, self.isConnected,
                  self.sceneManager.companionCrosshairWailaSync,
                  self.lastAutoInspectedCrosshair == blk else { return }
            self.sendInspectRequest(
                fx: Float(blk.x) + 0.5,
                fy: Float(blk.y) + 0.5,
                fz: Float(blk.z) + 0.5,
                dim: dim
            )
        }
    }

    private func handleBinaryFrame(_ data: Data, gen: UInt64) {
        guard let (msgRaw, payload) = WireDecoder.decodeHeader(data),
              let msgType = WireMsgType(rawValue: msgRaw) else {
            return
        }
        switch msgType {
        case .helloAtlas:
            // Decode the 8192x8192 PNG on the serial wireDecodeQueue so 0x01 -> 0x0C -> 0x02 -> 0x03 -> 0x04
            // apply in strict wire FIFO order on MainActor (eliminates pre-atlas patch drops & out-of-order wipes!).
            wireDecodeQueue.async { [weak self] in
                guard let packet = WireDecoder.decodeHelloAtlas(payload),
                      let uiImage = UIImage(data: packet.pngData),
                      let cgImage = uiImage.cgImage else { return }
                let name = packet.worldName
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.connectionGen == gen else { return }
                        if self.worldName != name {
                            self.worldName = name
                        }
                        self.sceneManager.installAtlas(cgImage: cgImage)
                    }
                }
            }
        case .nearSubchunkMesh:
            // Decode binary mesh buffers on a bounded FIFO background queue; hand off via serial DispatchQueue.main.async
            // so 0x02 / 0x03 / 0x04 / 0x0C preserve strict wire FIFO order on MainActor (zero zombie tiles!).
            wireDecodeQueue.async { [weak self] in
                guard let packet = WireDecoder.decodeNearSubchunk(payload) else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.connectionGen == gen else { return }
                        self.sceneManager.enqueueSubchunk(packet)
                    }
                }
            }
        case .dhLodTileMesh:
            // Decode either the 256x256 DH ratio-encoded block texture atlas (tier == 0xFF) or a DH regional LOD tile
            wireDecodeQueue.async { [weak self] in
                if let atlasPng = WireDecoder.decodeDhBlockAtlas(payload) {
                    guard let uiImg = UIImage(data: atlasPng), let cgImg = uiImg.cgImage else { return }
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.connectionGen == gen else { return }
                            self.sceneManager.installDhBlockAtlas(cgImage: cgImg)
                        }
                    }
                    return
                }
                guard let packet = WireDecoder.decodeDhLodTileMesh(payload) else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.connectionGen == gen else { return }
                        self.sceneManager.enqueueDhLodTile(packet)
                    }
                }
            }
        case .meshUnload:
            // Route unloads through wireDecodeQueue + DispatchQueue.main.async so an unload NEVER overtakes a queued tile!
            wireDecodeQueue.async { [weak self] in
                guard let packet = WireDecoder.decodeMeshUnload(payload) else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.connectionGen == gen else { return }
                        if packet.kind == 0 {
                            self.sceneManager.unloadSubchunk(dim: packet.dim, cx: packet.x, cy: packet.yOrTier, cz: packet.z)
                        } else if packet.kind == 1 {
                            self.sceneManager.unloadDhLodTile(
                                dim: packet.dim,
                                tier: UInt8(clamping: packet.yOrTier),
                                rx: packet.x,
                                rz: packet.z
                            )
                        }
                    }
                }
            }
        case .entityBatch:
            if let packet = WireDecoder.decodePlayerBeacon(payload),
               packet.dim == sceneManager.currentDimension {
                sceneManager.updatePlayerBeacon(
                    x: packet.x,
                    y: packet.y,
                    z: packet.z,
                    yawDeg: packet.yawDeg,
                    lookBlock: packet.lookBlock
                )
                handleCompanionCrosshairSync(lookBlock: packet.lookBlock, dim: packet.dim)
            }
        case .telemetryTick:
            if let tick = try? jsonDecoder.decode(TelemetryTick.self, from: payload) {
                telemetry = tick
                if abs(tpsDisplay - tick.tps) >= 0.5 {
                    tpsDisplay = tick.tps
                }
                if abs(msptDisplay - tick.mspt) >= 1.5 {
                    msptDisplay = tick.mspt
                }
                if let dn = tick.dimName, !dn.isEmpty, dimensionName != dn {
                    dimensionName = dn
                }

                if let dim = tick.dim {
                    let prevDim = sceneManager.currentDimension
                    let prevAnchor = sceneManager.isBaseAnchorActiveForCurrentDim
                    sceneManager.handleDimensionUpdate(
                        dim: dim,
                        name: tick.dimName ?? "Dimension \(dim)",
                        origin: SIMD3<Float>(Float(tick.originX), Float(tick.originY), Float(tick.originZ))
                    )
                    if dim != prevDim || sceneManager.isBaseAnchorActiveForCurrentDim != prevAnchor {
                        sendActiveCameraFocus()
                    }
                } else {
                    sceneManager.setWorldOrigin(
                        SIMD3<Float>(Float(tick.originX), Float(tick.originY), Float(tick.originZ))
                    )
                }
                sceneManager.applyEnvironmentTelemetry(tick)
                onTelemetryTick?(tick)
            }
        case .alertBeacons:
            if let batch = try? jsonDecoder.decode(AlertBeaconBatch.self, from: payload) {
                sceneManager.updateAlertBeacons(batch.alerts)
            }
        case .inspectResponse:
            if payload.count < 256,
               payload.range(of: Self.runSelfTestMarker) != nil,
               let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
               (obj["runSelfTest"] as? Bool) == true {
                onSelfTestRequested?()
                break
            }
            if payload.range(of: Self.widgetPollMarker) != nil,
               let pollBatch = try? jsonDecoder.decode(WidgetPollBatch.self, from: payload),
               pollBatch.widgetPoll == true {
                onWidgetPollResult?(pollBatch.blocks)
                break
            }
            guard let result = try? jsonDecoder.decode(InspectResult.self, from: payload) else { break }
            if result.validateId != nil {
                onValidateResult?(result)
                break
            }
            // Updates that arrive after cancellation belong to a dismissed primary inspector.
            guard isInspectStreamActive else { break }
            if sceneManager.inspectedBlock != result {
                sceneManager.setInspectedBlock(result)
                onInspectResult?(result)
            }
        case .atlasTilePatch:
            // Decode incremental active-atlas & animation tile PNGs on the FIFO background queue
            wireDecodeQueue.async { [weak self] in
                let patches = WireDecoder.decodeAtlasTilePatches(payload)
                var decoded: [(Int, Int, Int, Int, CGImage)] = []
                decoded.reserveCapacity(patches.count)
                for p in patches {
                    if let ui = UIImage(data: p.pngData), let cg = ui.cgImage {
                        decoded.append((p.destX, p.destY, p.width, p.height, cg))
                    }
                }
                guard !decoded.isEmpty else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.connectionGen == gen else { return }
                        self.sceneManager.applyAtlasTilePatches(decoded)
                    }
                }
            }
        default:
            break
        }
    }
}
