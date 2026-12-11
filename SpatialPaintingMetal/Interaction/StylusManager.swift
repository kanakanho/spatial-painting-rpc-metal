//
//  StylusManager.swift
//  SpatialPaintingMetal
//
//  空間スタイラスの接続・位置・ボタン。位置は ARKit の AccessoryTrackingProvider で取る。
//

import ARKit
import CoreHaptics
@preconcurrency import GameController

@MainActor
@Observable
final class StylusManager {
    /// スタイラス先端（aim）のワールド変換。未接続・未追跡なら nil
    private(set) var aimTransform: simd_float4x4?
    /// 接続されているか
    private(set) var isConnected: Bool = false
    /// 先端（tip）が押されているか
    private(set) var isTipPressed: Bool = false

    /// 主ボタン・副ボタンが押されたときの処理
    var onPrimaryButton: (() -> Void)?
    var onSecondaryButton: (() -> Void)?

    private var session: ARKitSession?
    private var provider: AccessoryTrackingProvider?
    private var currentStylus: GCStylus?
    private var hapticPlayer: CHHapticPatternPlayer?
    private var hapticEngine: CHHapticEngine?
    private var observers: [NSObjectProtocol] = []
    private var trackingTask: Task<Void, Never>?

    func start() {
        for stylus in GCStylus.styli where stylus.productCategory == GCProductCategorySpatialStylus {
            Task { await setup(stylus: stylus) }
        }
        observers.append(
            NotificationCenter.default.addObserver(forName: .GCStylusDidConnect, object: nil, queue: .main) { [weak self] note in
                guard let stylus = note.object as? GCStylus, stylus.productCategory == GCProductCategorySpatialStylus else { return }
                Task { @MainActor in await self?.setup(stylus: stylus) }
            })
        observers.append(
            NotificationCenter.default.addObserver(forName: .GCStylusDidDisconnect, object: nil, queue: .main) { [weak self] note in
                guard let stylus = note.object as? GCStylus else { return }
                Task { @MainActor in self?.disconnect(stylus: stylus) }
            })
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        trackingTask?.cancel()
        session?.stop()
        session = nil
        provider = nil
        currentStylus = nil
        isConnected = false
        aimTransform = nil
    }

    private func setup(stylus: GCStylus) async {
        guard AccessoryTrackingProvider.isSupported else { return }
        do {
            let accessory = try await Accessory(device: stylus)
            let provider = AccessoryTrackingProvider(accessories: [accessory])
            let session = ARKitSession()
            try await session.run([provider])
            self.session?.stop()
            self.session = session
            self.provider = provider
            self.currentStylus = stylus
            self.isConnected = true
            setupHaptics(stylus)
            setupInputs(stylus)
            print("📍 Available locations: \(accessory.locations)")
        } catch {
            print("Failed to start accessory tracking: \(error)")
        }
    }

    private func disconnect(stylus: GCStylus) {
        guard stylus === currentStylus else { return }
        session?.stop()
        session = nil
        provider = nil
        currentStylus = nil
        isConnected = false
        aimTransform = nil
        isTipPressed = false
    }

    /// 毎フレーム呼び、最新の先端位置を更新する
    func update() {
        guard let provider, let anchor = provider.latestAnchors.first, anchor.isTracked else {
            aimTransform = nil
            return
        }
        let space = anchor.coordinateSpace(for: .aim, correction: .none)
        aimTransform = space.ancestorFromSpaceTransformFloat().matrix
    }

    private func setupHaptics(_ stylus: GCStylus) {
        guard let haptics = stylus.haptics, let engine = haptics.createEngine(withLocality: .default) else { return }
        do {
            try engine.start()
            let pattern = try CHHapticPattern(
                events: [
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.8),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
                        ], relativeTime: 0)
                ], parameters: [])
            hapticPlayer = try engine.makePlayer(with: pattern)
            hapticEngine = engine
        } catch {
            print("❌ Failed to setup haptics: \(error)")
        }
    }

    func playHaptic() {
        try? hapticPlayer?.start(atTime: CHHapticTimeImmediate)
    }

    private func setupInputs(_ stylus: GCStylus) {
        guard let input = stylus.input else { return }
        input.inputStateQueueDepth = 1
        input.inputStateAvailableHandler = { [weak self] input in
            var primary = false
            var secondary = false
            var tip = false
            while let state = input.nextInputState() {
                if state.buttons[.stylusPrimaryButton]?.pressedInput.isPressed == true { primary = true }
                if let v = state.buttons[.stylusSecondaryButton]?.forceInput?.value, v > 0 { secondary = true }
                if state.buttons[.stylusTip]?.pressedInput.isPressed == true { tip = true }
            }
            Task { @MainActor in
                guard let self else { return }
                self.isTipPressed = tip
                if primary { self.onPrimaryButton?() }
                if secondary { self.onSecondaryButton?() }
            }
        }
    }
}
