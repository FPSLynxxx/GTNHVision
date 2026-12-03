import Foundation
import Combine
import UIKit

@MainActor
final class BridgeClient: ObservableObject {
    @Published var hostAddress: String = "192.168.1.99:8765"
    @Published var isConnected: Bool = false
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
    /// Tier C: Triggered when a test/soak bridge sends `0x09 {"runSelfTest":true}`.
    var onSelfTestRequested: (() -> Void)?

    init() {
        profiler.configure { [weak self] snap in
            self?.sendClientPerf(snap)
        }
    }

    private var wsTask: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    /// True between an inspect request and its cancellation; the bridge streams tooltip updates meanwhile.
    private var isInspectStreamActive = false
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    func connect() {
        disconnect()
        sceneManager.resetWorldOriginLock()
        let cleaned = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "ws://\(cleaned)/ws") else {
            statusText = "Invalid host"
            return
        }
        statusText = "Connecting..."
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024 * 1024 // Allow large texture atlas PNG
        wsTask = task
        task.resume()

        receiveLoopTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop(task: task)
        }
    }

    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        if isConnected { isConnected = false }
        statusText = "Disconnected"
        isInspectStreamActive = false
    }

    func sendCameraFocus(dim: Int32, x: Float, y: Float, z: Float, immersive: Bool, nearRadius: UInt8, dhEnabled: Bool) {
        guard let wsTask, isConnected else { return }
        let frame = WireDecoder.encodeCameraFocus(
            dim: dim,
            x: x,
            y: y,
            z: z,
            immersive: immersive,
            nearRadius: nearRadius,
            dhEnabled: dhEnabled
        )
        wsTask.send(.data(frame)) { _ in }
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

    func sendValidateRequest(validateId: String, x: Int, y: Int, z: Int, expectedName: String) {
        guard let wsTask, isConnected,
              let frame = WireDecoder.encodeValidateRequest(
                validateId: validateId, x: x, y: y, z: z, expectedName: expectedName
              ) else { return }
        wsTask.send(.data(frame)) { _ in }
    }

    /// Polls live metrics ONLY for the exact `(x, y, z)` coordinates explicitly assigned by the user in Custom GUIs.
    func sendWidgetPoll(coords: [(x: Int, y: Int, z: Int)]) {
        guard let wsTask, isConnected, !coords.isEmpty else { return }
        let arrays = coords.prefix(32).map { [$0.x, $0.y, $0.z] }
        guard let json = try? JSONSerialization.data(withJSONObject: ["pollBlocks": arrays]) else { return }
        var frame = Data(capacity: 5 + json.count)
        frame.append(WireMsgType.inspectRequest.rawValue)
        var len = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(json)
        wsTask.send(.data(frame)) { _ in }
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

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                if !isConnected {
                    isConnected = true
                    statusText = "Connected"
                    onConnected?()
                }
                if case .data(let data) = message {
                    handleBinaryFrame(data)
                }
            } catch {
                if !Task.isCancelled {
                    isConnected = false
                    statusText = "Disconnected (\(error.localizedDescription))"
                }
                break
            }
        }
    }

    private func handleBinaryFrame(_ data: Data) {
        guard let (msgRaw, payload) = WireDecoder.decodeHeader(data),
              let msgType = WireMsgType(rawValue: msgRaw) else {
            return
        }
        switch msgType {
        case .helloAtlas:
            // Decode the 8192x8192 PNG off the main thread so connecting never stalls the 90 fps compositor!
            Task { @MainActor [weak self] in
                let decoded: (String, CGImage)? = await Task.detached(priority: .userInitiated) {
                    guard let packet = WireDecoder.decodeHelloAtlas(payload),
                          let uiImage = UIImage(data: packet.pngData),
                          let cgImage = uiImage.cgImage else { return nil }
                    return (packet.worldName, cgImage)
                }.value
                guard let self, let (name, cgImage) = decoded else { return }
                if self.worldName != name {
                    self.worldName = name
                }
                self.sceneManager.installAtlas(cgImage: cgImage)
            }
        case .nearSubchunkMesh:
            // Decode binary mesh buffers off the main thread before enqueueing on @MainActor
            Task { @MainActor [weak self] in
                let packet = await Task.detached(priority: .userInitiated) {
                    WireDecoder.decodeNearSubchunk(payload)
                }.value
                guard let self, let packet else { return }
                self.sceneManager.enqueueSubchunk(packet)
            }
        case .meshUnload:
            if let packet = WireDecoder.decodeMeshUnload(payload), packet.kind == 0 {
                sceneManager.unloadSubchunk(dim: packet.dim, cx: packet.x, cy: packet.yOrTier, cz: packet.z)
            }
        case .entityBatch:
            if let packet = WireDecoder.decodePlayerBeacon(payload) {
                sceneManager.updatePlayerBeacon(x: packet.x, y: packet.y, z: packet.z, yawDeg: packet.yawDeg)
            }
        case .telemetryTick:
            if let tick = try? JSONDecoder().decode(TelemetryTick.self, from: payload) {
                telemetry = tick
                if abs(tpsDisplay - tick.tps) >= 0.1 {
                    tpsDisplay = tick.tps
                }
                if abs(msptDisplay - tick.mspt) >= 0.2 {
                    msptDisplay = tick.mspt
                }
                if let dn = tick.dimName, !dn.isEmpty, dimensionName != dn {
                    dimensionName = dn
                }

                if let dim = tick.dim {
                    sceneManager.handleDimensionUpdate(
                        dim: dim,
                        name: tick.dimName ?? "Dimension \(dim)",
                        origin: SIMD3<Float>(Float(tick.originX), Float(tick.originY), Float(tick.originZ))
                    )
                } else {
                    sceneManager.setWorldOrigin(
                        SIMD3<Float>(Float(tick.originX), Float(tick.originY), Float(tick.originZ))
                    )
                }
                sceneManager.applyEnvironmentTelemetry(tick)
                onTelemetryTick?(tick)
            }
        case .alertBeacons:
            if let batch = try? JSONDecoder().decode(AlertBeaconBatch.self, from: payload) {
                sceneManager.updateAlertBeacons(batch.alerts)
            }
        case .inspectResponse:
            if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
               (obj["runSelfTest"] as? Bool) == true {
                onSelfTestRequested?()
                break
            }
            if let pollBatch = try? JSONDecoder().decode(WidgetPollBatch.self, from: payload),
               pollBatch.widgetPoll == true {
                onWidgetPollResult?(pollBatch.blocks)
                break
            }
            guard let result = try? JSONDecoder().decode(InspectResult.self, from: payload) else { break }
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
            // Decode incremental active-atlas & animation tile PNGs off the main thread
            Task { @MainActor [weak self] in
                let decoded: [(Int, Int, Int, Int, CGImage)] = await Task.detached(priority: .userInitiated) {
                    let patches = WireDecoder.decodeAtlasTilePatches(payload)
                    var out: [(Int, Int, Int, Int, CGImage)] = []
                    out.reserveCapacity(patches.count)
                    for p in patches {
                        if let ui = UIImage(data: p.pngData), let cg = ui.cgImage {
                            out.append((p.destX, p.destY, p.width, p.height, cg))
                        }
                    }
                    return out
                }.value
                guard let self, !decoded.isEmpty else { return }
                self.sceneManager.applyAtlasTilePatches(decoded)
            }
        default:
            break
        }
    }
}
