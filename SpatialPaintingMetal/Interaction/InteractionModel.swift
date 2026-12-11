//
//  InteractionModel.swift
//  SpatialPaintingMetal
//
//  spatial-painting-rpc の ViewModel と ImmersiveView の処理（ハンドトラッキング、左手のパレット、
//  指先の当たり判定、ドラッグでの描画・編集、座標共有）を RealityKit なしで行う。
//

import ARKit
import Foundation
import ImmersiveRPCKit
import SwiftUI
import UIKit

@MainActor
@Observable
final class InteractionModel {
    enum AuthoringMode {
        case draw
        case edit
        case bezier
    }

    @ObservationIgnored unowned let app: AppModel
    @ObservationIgnored let stylus = StylusManager()

    // MARK: ARKit
    @ObservationIgnored private(set) var session = ARKitSession()
    @ObservationIgnored private(set) var handTracking = HandTrackingProvider()
    @ObservationIgnored private(set) var worldTracking = WorldTrackingProvider()
    @ObservationIgnored private var environmentLight: EnvironmentLightEstimationProvider?
    @ObservationIgnored private var environmentProbes: [UUID: EnvironmentProbeAnchor] = [:]
    @ObservationIgnored private var selectedProbeId: UUID?
    @ObservationIgnored private var probeVersion = 0
    @ObservationIgnored private var environmentTask: Task<Void, Never>?

    // MARK: 状態（元アプリの ViewModel と同じ）
    var authoringMode: AuthoringMode = .draw
    var clearTime: Int = 0
    var isEraserMode: Bool = false
    var isSelectorMode: Bool = false
    var isStylusButtonPressed: Bool = false
    var isHandGripped: Bool = false

    var latestRightIndexFingerCoordinates: simd_float4x4 = .identity4x4
    private var rightHand: HandAnchor?
    private var leftHand: HandAnchor?

    // 左手の向き
    var normalVector: SIMD3<Float> = .zero
    var planeNormalVector: SIMD3<Float> = .zero
    var unitVector: SIMD3<Float> = .zero
    var planePoint: SIMD3<Float> = .zero
    private var isHandOpen: Bool = false
    let senseThreshold: Float = 0.3
    let distanceThreshold: Float = 0.8

    // ボタン・モード切り替え
    private var plateTransform: simd_float4x4?
    private var modeTransforms: [String: simd_float4x4] = [:]
    private var isButtonPressed = false
    private var isButton2Pressed = false
    private let keyDownHeight: Float = 0.005

    // 指先
    private(set) var fingerAppearances: [FingerKind: FingerAppearance] = [
        .rightHand: .plain(.white),
        .stylus: .plain(.white),
    ]
    private var contacts: [FingerKind: Set<ColliderID>] = [:]
    private var wasStylusConnected = false

    // 座標共有
    private var initBallTransform: simd_float4x4?
    private var guideBallPosition: SIMD3<Float>?
    private var lastRequestedTransform = false
    private var lastMatrixCount = 0
    private var lastAffineMatrixs: [Int: simd_float4x4] = [:]

    // ドラッグ（元アプリの DragGesture + MagnifyGesture）
    private struct ActivePinch {
        var startPosition: SIMD3<Float>?
        var position: SIMD3<Float>?
    }
    private var activePinches: [SpatialEventCollection.Event.ID: ActivePinch] = [:]
    private var dragTargetsBoundingBox = false
    private var sourceBoxTranslation: SIMD3<Float>?
    private var sourceBoxRotation: simd_quatf?
    private var sourceBoxScale: SIMD3<Float>?
    private var magnifyStartDistance: Float?
    private var wasDragging = false
    private var isCurrentSendPoint = false
    private var lastIndexPose: SIMD3<Float>?
    private var initIndexPose: SIMD3<Float>?

    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var handTask: Task<Void, Never>?

    var canvas: PaintingCanvas { app.paintingCanvas }
    var palette: ColorPalette { app.palette }
    var rpc: RPCModel { app.rpcModel }
    var coordinateTransforms: CoordinateTransforms { app.coordinateTransforms }
    var myId: UUID { app.mcPeerIDUUIDWrapper.myId }
    var myHash: Int { app.mcPeerIDUUIDWrapper.mine.hash }

    init(app: AppModel) {
        self.app = app
        stylus.onPrimaryButton = { [weak self] in self?.stylusPrimaryButtonPressed() }
        stylus.onSecondaryButton = { [weak self] in self?.stylusSecondaryButtonPressed() }
    }

    // MARK: - 開始・終了

    func start() {
        session = ARKitSession()
        handTracking = HandTrackingProvider()
        worldTracking = WorldTrackingProvider()
        environmentProbes.removeAll()
        selectedProbeId = nil
        app.environmentLightStore.publish(nil)
        let environment = EnvironmentLightEstimationProvider.isSupported ? EnvironmentLightEstimationProvider() : nil
        environmentLight = environment
        let session = session
        let hand = handTracking
        let world = worldTracking
        Task {
            #if !targetEnvironment(simulator)
                var providers: [any DataProvider] = [hand, world]
                if let environment { providers.append(environment) }
                do {
                    try await session.run(providers)
                } catch {
                    print("Failed to start session: \(error)")
                }
            #else
                try? await session.run([world])
            #endif
        }
        environmentTask?.cancel()
        if let environment {
            environmentTask = Task { [weak self] in
                for await update in environment.anchorUpdates {
                    self?.handleEnvironmentProbe(update)
                }
            }
        }
        stylus.start()
        #if targetEnvironment(simulator)
            setupSimulatorDemo()
        #endif
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(11))
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        environmentTask?.cancel()
        environmentTask = nil
        app.environmentLightStore.publish(nil)
        session.stop()
        stylus.stop()
        palette.disable()
        plateTransform = nil
        activePinches.removeAll()
        contacts.removeAll()
    }

    #if targetEnvironment(simulator)
        /// シミュレーターには手がないので、描画を確認するためのストロークとパレットを正面に置く
        /// （シミュレーターでは頭の位置が原点なので、目の高さ = y 0 付近に置く）
        private func setupSimulatorDemo() {
            guard canvas.strokes.isEmpty else { return }
            let center = SIMD3<Float>(0.1, 0.42, -1.2)
            for (k, color) in [UIColor.red, .cyan, .yellow].enumerated() {
                var points: [SIMD3<Float>] = []
                for i in 0..<120 {
                    let t = Float(i) / 119
                    let angle = t * 4 * .pi + Float(k) * 2.1
                    let r: Float = 0.08 + 0.12 * t
                    points.append(center + SIMD3(cos(angle) * r, (t - 0.5) * 0.3 + Float(k - 1) * 0.05, sin(angle) * r * 0.5))
                }
                let stroke = BezierStroke(uuid: UUID(), points: points, color: color, maxRadius: 0.006 + Float(k) * 0.004)
                stroke.bezierPoints = points2Beziers(strokeId: stroke.uuid, points: points)
                canvas.addBezierStroke(stroke)
            }
            palette.enable()
            palette.updatePosition(position: SIMD3(-0.45, -0.25, -0.9), unitVector: SIMD3(1, 0, 0), distVector: SIMD3(0, 0, 1))
            palette.selectedBasicColorName = "red"
            palette.colorScales["red"] = 1.3
            palette.showSubColors(of: "red")
            palette.updatePosition(position: SIMD3(-0.45, -0.25, -0.9), unitVector: SIMD3(1, 0, 0), distVector: SIMD3(0, 0, 1))
            let plateCenter = SIMD3<Float>(0.4, -0.15, -0.8)
            plateTransform = makeBoxTransformMatrix(center: plateCenter, longAxis: SIMD3(0, 0, -1), size: SIMD3(repeating: 2.5))
            modeTransforms["edit"] = makeBoxTransformMatrix(center: plateCenter + SIMD3(0, 0.1, 0), longAxis: SIMD3(0, 0, -1), size: SIMD3(repeating: 2.0))
            modeTransforms["draw"] = makeBoxTransformMatrix(center: plateCenter + SIMD3(0.08, 0.1, 0), longAxis: SIMD3(0, 0, -1), size: SIMD3(repeating: 2.5))
            modeTransforms["bezier"] = makeBoxTransformMatrix(center: plateCenter + SIMD3(-0.08, 0.1, 0), longAxis: SIMD3(0, 0, -1), size: SIMD3(repeating: 2.0))
            initBallTransform = simd_float4x4(translation: SIMD3(0, -0.3, -0.8))
        }
    #endif

    // MARK: - 部屋の明るさ・色（環境プローブ）

    /// 頭に最も近いプローブを選び、Renderer へ渡す
    private func handleEnvironmentProbe(_ update: AnchorUpdate<EnvironmentProbeAnchor>) {
        switch update.event {
        case .added, .updated:
            environmentProbes[update.anchor.id] = update.anchor
        case .removed:
            environmentProbes.removeValue(forKey: update.anchor.id)
        @unknown default:
            break
        }
        let head = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime())?.originFromAnchorTransform.translation3 ?? .zero
        let nearest = environmentProbes.values
            .filter { $0.environmentTexture != nil }
            .min { distance($0.originFromAnchorTransform.translation3, head) < distance($1.originFromAnchorTransform.translation3, head) }
        guard let nearest, let texture = nearest.environmentTexture else {
            selectedProbeId = nil
            app.environmentLightStore.publish(nil)
            return
        }
        // 選んでいるプローブが変わったか、そのプローブが更新されたときだけ渡し直す
        if nearest.id != selectedProbeId || nearest.id == update.anchor.id {
            selectedProbeId = nearest.id
            probeVersion &+= 1
            app.environmentLightStore.publish(EnvironmentProbe(texture: texture, originFromProbe: nearest.originFromAnchorTransform, version: probeVersion))
        }
    }

    // MARK: - 毎フレームの更新

    private func tick() {
        updateHands()
        stylus.update()
        handleStylusConnectionChange()
        updatePinchPose()
        if !activePinches.isEmpty || stylus.isTipPressed {
            wasDragging = true
            dragChanged()
        } else if wasDragging {
            wasDragging = false
            dragEnded()
        }
        updateCollisions()
        watchCoordinateTransforms()
        app.snapshotStore.publish(buildSnapshot())
    }

    private func updateHands() {
        let anchors = handTracking.latestAnchors
        if let right = anchors.rightHand, right.isTracked {
            rightHand = right
            if let tip = right.handSkeleton?.joint(.indexFingerTip) {
                latestRightIndexFingerCoordinates = right.originFromAnchorTransform * tip.anchorFromJointTransform
            }
        }
        if let left = anchors.leftHand, left.isTracked {
            leftHand = left
            watchLeftPalm(handAnchor: left)
        }
    }

    /// 右手の親指と人差し指が近いとき、つまんでいる位置を記録する（元アプリの ClosureComponent）
    private func updatePinchPose() {
        guard let anchor = rightHand, let skeleton = anchor.handSkeleton else { return }
        let thumb = (anchor.originFromAnchorTransform * skeleton.joint(.thumbTip).anchorFromJointTransform).translation3
        let index = (anchor.originFromAnchorTransform * skeleton.joint(.indexFingerTip).anchorFromJointTransform).translation3
        if length(thumb - index) < 0.03 {
            if lastIndexPose == nil, initIndexPose == nil {
                initIndexPose = index
            }
            lastIndexPose = index
        } else {
            lastIndexPose = nil
            initIndexPose = nil
        }
    }

    // MARK: - 左手の掌（元アプリの watchLeftPalm）

    private func watchLeftPalm(handAnchor: HandAnchor) {
        guard let skeleton = handAnchor.handSkeleton,
            let rightAnchor = rightHand, let rightSkeleton = rightAnchor.handSkeleton
        else { return }
        func pos(_ joint: HandSkeleton.JointName) -> SIMD3<Float> {
            (handAnchor.originFromAnchorTransform * skeleton.joint(joint).anchorFromJointTransform).translation3
        }
        let middlePos = pos(.middleFingerTip)
        let littlePos = pos(.littleFingerTip)
        let thumbPos = pos(.thumbTip)
        let wristPos = pos(.wrist)
        let middleKnucklePos = pos(.middleFingerKnuckle)
        let positionPoint = pos(.middleFingerIntermediateBase)

        let handSize = max(distance(wristPos, middleKnucklePos), 0.1)
        let threshold = handSize * 0.5
        let flag = [distance(middlePos, thumbPos), distance(middlePos, littlePos), distance(middlePos, wristPos)].allSatisfy { $0 > threshold }
        isHandGripped = [distance(middlePos, thumbPos), distance(middlePos, littlePos), distance(thumbPos, littlePos)].allSatisfy { $0 < threshold }

        if !flag {
            isHandOpen = false
            palette.disable()
            return
        }

        // 掌の座標軸
        let axis = simd_normalize(middlePos - wristPos)
        let little = simd_normalize(perpendicularVectorFromPointToSegment(a: wristPos, b: middlePos, c: littlePos))
        let normal = simd_cross(axis, little)
        let center = (wristPos + middlePos) / 2
        isHandOpen = true
        normalVector = normal
        planeNormalVector = axis
        unitVector = little
        planePoint = center

        // 掌が上を向いたら、保存・読み込みボタンとモード切り替えを出す
        if simd_dot(normalVector, SIMD3<Float>(0, 1, 0)) > senseThreshold {
            let point = extendedPoint(planePoint, normalVector, 0.05)
            plateTransform = makeBoxTransformMatrix(center: point, longAxis: planeNormalVector, size: SIMD3(repeating: 2.5))
            let unitVector2 = projectOntoPlane(vector: unitVector, normalVector: SIMD3<Float>(0, 1, 0))
            let point2 = extendedPoint(planePoint, normalVector, 0.15)
            let point3 = extendedPoint(point2, unitVector2, 0.08)
            let point4 = extendedPoint(point2, unitVector2, -0.08)
            let drawScale: Float = authoringMode == .draw ? 2.5 : 2.0
            let editScale: Float = authoringMode == .edit ? 2.5 : 2.0
            let bezierScale: Float = authoringMode == .bezier ? 2.5 : 2.0
            modeTransforms["edit"] = makeBoxTransformMatrix(center: point2, longAxis: planeNormalVector, size: SIMD3(repeating: editScale))
            modeTransforms["draw"] = makeBoxTransformMatrix(center: point3, longAxis: planeNormalVector, size: SIMD3(repeating: drawScale))
            modeTransforms["bezier"] = makeBoxTransformMatrix(center: point4, longAxis: planeNormalVector, size: SIMD3(repeating: bezierScale))
        } else {
            plateTransform = nil
            modeTransforms.removeAll()
        }

        // 掌が下を向き、右手が近いときに色のパレットを出す
        let rightWrist = (rightAnchor.originFromAnchorTransform * rightSkeleton.joint(.wrist).anchorFromJointTransform).translation3
        let isShow = simd_dot(normalVector, SIMD3<Float>(0, -1, 0)) > senseThreshold && distance(positionPoint, rightWrist) < distanceThreshold
        if !isShow {
            palette.disable()
            return
        }
        palette.enable()
        palette.updatePosition(position: positionPoint, unitVector: unitVector, distVector: planeNormalVector)
    }

    // MARK: - スタイラス

    private func handleStylusConnectionChange() {
        if stylus.isConnected != wasStylusConnected {
            wasStylusConnected = stylus.isConnected
            if stylus.isConnected {
                contacts[.rightHand] = []
                recallColor(.stylus)
            } else {
                contacts[.stylus] = []
                recallColor(.rightHand)
            }
        }
    }

    private func stylusPrimaryButtonPressed() {
        isStylusButtonPressed = true
        if isEraserMode {
            recallColor(.stylus)
            isEraserMode = false
        } else {
            isStylusButtonPressed = false
        }
    }

    private func stylusSecondaryButtonPressed() {
        fingerAppearances[.stylus] = .metal(UIColor.silver.withAlphaComponent(0.2))
        isEraserMode = true
        palette.selectedToolName = "eraser"
        _ = recordTime(isBegan: true)
    }

    // MARK: - ピンチ（CompositorServices の空間イベント）

    func handleSpatialEvents(_ events: SpatialEventCollection) {
        for event in events {
            let position = event.inputDevicePose.map { SIMD3<Float>(Float($0.pose3D.position.x), Float($0.pose3D.position.y), Float($0.pose3D.position.z)) }
            switch event.phase {
            case .active:
                if activePinches[event.id] == nil {
                    if activePinches.isEmpty {
                        dragBegan(ray: event.selectionRay)
                    }
                    activePinches[event.id] = ActivePinch(startPosition: position, position: position)
                    if activePinches.count == 2 {
                        magnifyStartDistance = pinchDistance()
                        sourceBoxScale = canvas.boundingBoxScale
                    }
                } else {
                    activePinches[event.id]?.position = position
                }
            case .ended, .cancelled:
                activePinches.removeValue(forKey: event.id)
                if activePinches.count < 2 { magnifyStartDistance = nil }
            @unknown default:
                break
            }
        }
    }

    private func pinchDistance() -> Float? {
        let ps = activePinches.values.compactMap(\.position)
        guard ps.count >= 2 else { return nil }
        return distance(ps[0], ps[1])
    }

    private func dragBegan(ray: Ray3D?) {
        dragTargetsBoundingBox = false
        if !canvas.tmpStrokes.isEmpty, let ray {
            let o = SIMD3<Float>(Float(ray.origin.x), Float(ray.origin.y), Float(ray.origin.z))
            let d = SIMD3<Float>(Float(ray.direction.x), Float(ray.direction.y), Float(ray.direction.z))
            dragTargetsBoundingBox = canvas.boundingBoxOBB.intersect(rayOrigin: o, direction: normalize(d)) != nil
        }
        sourceBoxTranslation = canvas.boundingBoxTranslation
        sourceBoxRotation = canvas.boundingBoxRotation
        sourceBoxScale = canvas.boundingBoxScale
    }

    /// ドラッグ中（元アプリの DragGesture.onChanged）
    private func dragChanged() {
        if canvas.isControlMode {
            moveSelectedControlPoint()
            return
        }

        // 読み込んだストロークを動かす
        if !canvas.tmpStrokes.isEmpty {
            if dragTargetsBoundingBox { manipulateBoundingBox() }
            return
        }

        // ストロークの点を追加する
        guard !isEraserMode, authoringMode == .draw, coordinateTransforms.session.state == .initial else { return }
        let pos: SIMD3<Float>
        if stylus.isConnected {
            guard let aim = stylus.aimTransform else { return }
            pos = aim.translation3
        } else {
            guard let p = lastIndexPose else { return }
            pos = p
        }
        isCurrentSendPoint.toggle()
        if isCurrentSendPoint { return }
        if canvas.isStrokeJump(userId: myId, to: pos) {
            finishOwnStroke()
        }
        let uuid = UUID()
        canvas.addPoint(uuid, pos, userId: myId)
        let param = Painting.AddStrokePointParam(uuid: uuid, point: pos, userId: myId)
        rpc.sendTransformed(affineMatrixs: coordinateTransforms.affineMatrixs) { affine in
            PaintingEntity.UnicastMethod.addStrokePoint(param).applying(affineMatrix: affine)
        }
    }

    private func moveSelectedControlPoint() {
        guard canvas.isBezierSelected, let target = canvas.selectedBezier else { return }
        let pos: SIMD3<Float>
        if stylus.isConnected, let aim = stylus.aimTransform {
            pos = aim.translation3
            if initIndexPose == nil {
                initIndexPose = pos
                return
            }
        } else if !stylus.isConnected, let p = lastIndexPose {
            pos = p
        } else {
            return
        }
        guard let initPos = initIndexPose else { return }
        let dist = distance(initPos, pos)
        if dist < 0.01 || dist > 0.5 { return }
        let newPosition = canvas.selectedBezierPosition + pos - initPos
        canvas.moveControlPoint(strokeId: target.strokeId, controlPointId: target.pointId, controlType: target.type, newPosition: newPosition)
        let param = Painting.MoveControlPointParam(strokeId: target.strokeId, controlPointId: target.pointId, controlType: target.type, newPosition: newPosition)
        rpc.sendTransformed(affineMatrixs: coordinateTransforms.affineMatrixs) { affine in
            PaintingEntity.UnicastMethod.moveControlPoint(param).applying(affineMatrix: affine)
        }
    }

    private func manipulateBoundingBox() {
        guard let srcT = sourceBoxTranslation, let srcR = sourceBoxRotation, let srcS = sourceBoxScale else { return }
        let first = activePinches.values.first
        let delta: SIMD3<Float> = {
            guard let s = first?.startPosition, let p = first?.position else { return .zero }
            return p - s
        }()

        if isHandGripped {
            // 左手を握っているときは回転（水平 → Yaw, 垂直 → Pitch）
            let radiansPerMeter: Float = 13.6
            let yaw = delta.x * radiansPerMeter
            let pitch = -delta.y * radiansPerMeter
            var q = simd_quatf(angle: yaw, axis: [0, 1, 0]) * srcR
            let localX = normalize(q.act([1, 0, 0]))
            q = simd_quatf(angle: pitch, axis: localX) * q
            canvas.boundingBoxRotation = simd_normalize(q)
        } else if activePinches.count >= 2, let start = magnifyStartDistance, start > 0, let now = pinchDistance() {
            // 両手でつまんで拡大・縮小
            let magnification = now / start
            canvas.boundingBoxScale = srcS * magnification
            let factor = canvas.boundingBoxScale.sum() / 3.0
            for stroke in canvas.tmpStrokes {
                stroke.updateMaxRadiusAndRemesh(scaleFactor: factor)
            }
        } else {
            // 手の移動量を、箱までの距離に合わせて拡大して移動する
            let head = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime())?.originFromAnchorTransform.translation3 ?? .zero
            var gain: Float = 1
            if let hand = first?.startPosition {
                let handDist = max(distance(hand, head), 0.1)
                gain = max(1, distance(srcT, head) / handDist)
            }
            canvas.boundingBoxTranslation = srcT + delta * gain
        }
        canvas.updateTmpStrokeTransforms()
    }

    /// ドラッグ終了（元アプリの DragGesture.onEnded）
    private func dragEnded() {
        sourceBoxTranslation = nil
        sourceBoxRotation = nil
        sourceBoxScale = nil
        lastIndexPose = nil
        initIndexPose = nil

        if canvas.isControlMode {
            if canvas.isBezierSelected, let target = canvas.selectedBezier {
                if let p = canvas.position(of: target) {
                    canvas.setSelectedBezierPosition(p)
                }
                rpc.run(syncAll: PaintingEntity.request(.finishControlPoint(.init(strokeId: target.strokeId, controlPointId: target.pointId))))
            }
            return
        }

        if !isEraserMode, authoringMode == .draw, coordinateTransforms.session.state == .initial {
            finishOwnStroke()
        }
    }

    // MARK: - 当たり判定

    private func colliders() -> [Collider] {
        var result: [Collider] = []
        if palette.isEnabled {
            for id in palette.activeColorIDs {
                guard let p = palette.colorPositions[id] else { continue }
                let s = palette.colorScales[id] ?? 1
                result.append(Collider(id: .color(id), shape: .box(OrientedBox(transform: simd_float4x4(translation: p), halfExtents: SIMD3(repeating: 0.015 * s)))))
            }
            for tool in palette.toolBalls {
                guard let p = palette.toolPositions[tool.id] else { continue }
                let h = palette.toolRadius(tool.id)
                let id: ColliderID = tool.isEraser ? .eraser : .tool(tool.id)
                result.append(Collider(id: id, shape: .box(OrientedBox(transform: simd_float4x4(translation: p), halfExtents: SIMD3(repeating: h)))))
            }
        }
        if let plate = plateTransform {
            result.append(Collider(id: .button, shape: .box(OrientedBox(transform: plate * buttonOffset(pressed: isButtonPressed, second: false), halfExtents: SIMD3(0.02, 0.006825, 0.02)))))
            result.append(Collider(id: .button2, shape: .box(OrientedBox(transform: plate * buttonOffset(pressed: isButton2Pressed, second: true), halfExtents: SIMD3(0.02, 0.005, 0.02)))))
        }
        for (name, m) in modeTransforms {
            result.append(Collider(id: .mode(name), shape: .box(OrientedBox(transform: m, halfExtents: SIMD3(repeating: 0.02)))))
        }
        // ストロークは中心線との距離で当てる（線の太さの分だけ膨らませる）。
        // 描き終わったストロークは rootTransform が単位行列なので、points がそのままワールド座標
        for stroke in canvas.finishedStrokes {
            guard let bounds = stroke.pointBounds else { continue }
            let line = PolylineShape(points: stroke.points, radius: stroke.maxRadius, bounds: bounds)
            result.append(Collider(id: .clear(strokeId: stroke.uuid), shape: .polyline(line)))
        }
        if canvas.isControlMode {
            // 制御点は大量にあるので、指先の近くのものだけ当たり判定に入れる
            let fingers = Array(fingerPositions().values)
            func near(_ p: SIMD3<Float>) -> Bool {
                fingers.contains { simd_distance_squared($0, p) < 0.1 * 0.1 }
            }
            for stroke in canvas.strokes {
                for point in stroke.bezierPoints {
                    if let end = point.end, near(end) {
                        let t = ControlTarget(strokeId: stroke.uuid, pointId: point.uuid, type: .end)
                        result.append(Collider(id: .control(t), shape: .box(OrientedBox(transform: simd_float4x4(translation: end), halfExtents: SIMD3(0.011, 0.011, 0.02)))))
                    }
                    for type in [ControlPointType.startControl, .endControl] {
                        if let p = point.position(of: type), near(p) {
                            let t = ControlTarget(strokeId: stroke.uuid, pointId: point.uuid, type: type)
                            result.append(Collider(id: .control(t), shape: .box(OrientedBox(transform: simd_float4x4(translation: p), halfExtents: SIMD3(repeating: 0.01)))))
                        }
                    }
                }
            }
        }
        return result
    }

    private func fingerPositions() -> [FingerKind: SIMD3<Float>] {
        var result: [FingerKind: SIMD3<Float>] = [:]
        if stylus.isConnected {
            if let aim = stylus.aimTransform { result[.stylus] = aim.translation3 }
        } else if rightHand != nil {
            result[.rightHand] = latestRightIndexFingerCoordinates.translation3
        }
        return result
    }

    private func updateCollisions() {
        let all = colliders()
        let fingers = fingerPositions()
        for kind in [FingerKind.rightHand, .stylus] {
            let previous = contacts[kind] ?? []
            var current = Set<ColliderID>()
            if let p = fingers[kind] {
                for c in all where c.shape.intersects(sphereCenter: p, radius: 0.01) {
                    current.insert(c.id)
                }
            }
            contacts[kind] = current
            for id in current.subtracting(previous) { handleBegan(id, finger: kind) }
            for id in previous.subtracting(current) { handleEnded(id, finger: kind) }
        }
    }

    // MARK: - 当たり始め（元アプリの handleBegan）

    private func handleBegan(_ id: ColliderID, finger: FingerKind) {
        switch id {
        case .color(let name):
            didTouchColor(name, finger: finger)
        case .tool(let name):
            didTouchTool(name, finger: finger)
        case .eraser:
            activateEraser(finger: finger)
        case .control(let target):
            if initIndexPose == nil {
                selectControl(target)
            } else if stylus.isConnected {
                initIndexPose = nil
                selectControl(target)
            }
        case .clear(let strokeId):
            if isEraserMode, canvas.tmpStrokes.isEmpty, !canvas.isControlMode {
                deleteStroke(strokeId)
            } else if isSelectorMode {
                selectStroke(strokeId)
            }
        case .button:
            isButtonPressed = true
            _ = recordTime(isBegan: true)
        case .button2:
            isButton2Pressed = true
            _ = recordTime(isBegan: true)
        case .mode("draw"):
            authoringMode = .draw
            canvas.setIsControlMode(false)
            resetColor()
            canvas.setActiveColor(userId: myId, color: .white)
            palette.setActiveColor(color: .white)
            fingerAppearances[finger] = .plain(.silver)
            if canvas.confirmMovingStrokes() { sendTmpStrokes() }
            canvas.clearTmpStrokes()
            isSelectorMode = false
        case .mode("edit"):
            authoringMode = .edit
            canvas.setIsControlMode(false)
            resetColor()
            fingerAppearances[finger] = .metal(.silver)
            if canvas.confirmMovingStrokes() { sendTmpStrokes() }
            canvas.clearTmpStrokes()
            isEraserMode = false
            isSelectorMode = true
        case .mode("bezier"):
            authoringMode = .bezier
            if canvas.confirmMovingStrokes() { sendTmpStrokes() }
            canvas.clearTmpStrokes()
            resetColor()
            fingerAppearances[finger] = .plain(UIColor.silver.withAlphaComponent(0.2))
            isEraserMode = false
            isSelectorMode = false
            if canvas.isBezierSelected, let prev = canvas.selectedBezier {
                canvas.controlAppearances[prev] = .faded
            }
            canvas.selectedBezier = nil
            canvas.setIsBezierSelected(false)
            canvas.setIsControlMode(true)
        case .mode:
            break
        }
    }

    // MARK: - 当たり終わり（元アプリの handleEnded）

    private func handleEnded(_ id: ColliderID, finger: FingerKind) {
        switch id {
        case .color(let name):
            rpc.run(syncAll: PaintingEntity.request(.setStrokeColor(.init(userId: myId, strokeColorName: name))))
            if let color = palette.colorDictionary[name] {
                fingerAppearances[finger] = .plain(color)
            }
        case .eraser:
            if recordTime(isBegan: false) {
                rpc.run(syncAll: PaintingEntity.request(.removeAllStroke))
            }
        case .button:
            isButtonPressed = false
            if recordTime(isBegan: false) {
                let cleaned = canvas.strokes.removingShortStrokes(minPoints: 3)
                if cleaned.isEmpty { return }
                app.externalStrokeFileWrapper.writeStroke(strokes: cleaned, displayScale: 2, planeNormalVector: planeNormalVector, planePoint: planePoint)
                palette.playCameraShutterSound()
            }
        case .button2:
            isButton2Pressed = false
            if recordTime(isBegan: false) {
                toggleStrokeWindow()
            }
        default:
            break
        }
    }

    // MARK: - 当たり判定の処理

    private func didTouchColor(_ name: String, finger: FingerKind) {
        changeFingerColor(finger: finger, colorName: name)
        if authoringMode == .edit {
            canvas.changeColorOfMovingStrokes(palette.colorDictionary[name] ?? .black)
        } else if authoringMode == .draw {
            canvas.setMaxRadius(userId: myId, radius: 0.01)
            isEraserMode = false
        }
    }

    private func didTouchTool(_ name: String, finger: FingerKind) {
        rpc.run(syncAll: PaintingEntity.request(.changeFingerLineWidth(.init(userId: myId, toolName: name))))
        if let toolBall = palette.toolBalls.get(withID: name), let activeColor = canvas.individualStrokeDic[myId]?.activeColor {
            fingerAppearances[finger] = .plain(activeColor, radius: Float(toolBall.lineWidth))
        }
        if authoringMode == .edit {
            canvas.changeLineWidthOfMovingStrokes(Float(palette.toolBalls.get(withID: name)?.lineWidth ?? 1E-2))
        } else if authoringMode == .draw {
            isEraserMode = false
        }
    }

    private func activateEraser(finger: FingerKind) {
        fingerAppearances[finger] = .metal(UIColor.silver.withAlphaComponent(0.2))
        resetColor()
        isEraserMode = true
        palette.selectedToolName = "eraser"
        _ = recordTime(isBegan: true)
    }

    private func deleteStroke(_ strokeId: UUID) {
        rpc.run(syncAll: PaintingEntity.request(.removeStroke(.init(uuid: strokeId))))
    }

    private func selectStroke(_ strokeId: UUID) {
        guard let stroke = canvas.strokes.first(where: { $0.uuid == strokeId }) else { return }
        canvas.clearTmpStrokes()
        canvas.addMovingStrokes(stroke)
        canvas.addTmpStrokes(canvas.movingStrokes)
        if !palette.isEnabled {
            deleteStroke(strokeId)
        }
    }

    private func selectControl(_ target: ControlTarget) {
        let prev = canvas.selectedBezier
        if canvas.isBezierSelected, let prev, prev != target {
            canvas.controlAppearances[prev] = .faded
        } else if prev == target {
            return
        }
        if target.type == .end {
            canvas.controlAppearances[target] = .selectedEnd
            canvas.setSelectedBezier(target)
            palette.playBezierPointSound()
        } else {
            canvas.controlAppearances[target] = .selectedHandle
            canvas.setSelectedBezier(target)
            palette.playBezierHandleSound()
        }
        stylus.playHaptic()
    }

    /// 自分が描画中のストロークを確定する（自分の端末でベジェ化し、ベジェの情報と finishStroke を共有する）
    private func finishOwnStroke() {
        guard canvas.individualStrokeDic[myId]?.currentStroke != nil,
            let bezierStroke = canvas.individualPoints2Bezier(userId: myId)
        else { return }
        let points = bezierStroke.bezierPoints.map(\.data)
        rpc.sendTransformed(affineMatrixs: coordinateTransforms.affineMatrixs) { affine in
            .addBezierStrokePoints(.init(userId: self.myId, bezierPoints: points.map { $0.applying(affine) }))
        }
        rpc.run(syncAll: PaintingEntity.request(.finishStroke(.init(userId: myId))))
    }

    private func sendTmpStrokes() {
        let tmp = canvas.tmpStrokes
        rpc.sendTransformed(affineMatrixs: coordinateTransforms.affineMatrixs) { affine in
            .addBezierStrokes(.init(strokes: tmp.map { $0.transferData(affine: affine) }))
        }
    }

    private func toggleStrokeWindow() {
        let wrapper = app.externalStrokeFileWrapper
        if !wrapper.isFileManagerActive {
            app.openWindowAction?("ExternalStroke")
        } else {
            canvas.confirmTmpStrokes()
            sendTmpStrokes()
            canvas.clearTmpStrokes()
            app.dismissWindowAction?("ExternalStroke")
        }
        wrapper.isFileManagerActive.toggle()
    }

    // MARK: - 指先の色（元アプリの changeFingerColor / resetColor / recallColor）

    private func changeFingerColor(finger: FingerKind, colorName: String) {
        guard let colorBall = palette.colorBalls.get(withID: colorName) else { return }
        let prev = palette.selectedBasicColorName
        if prev != "", colorBall.isBasic {
            if prev == colorName { return }
            palette.colorScales[prev] = 1
            palette.hideSubColors(of: prev)
            palette.selectedBasicColorName = ""
        }
        guard let color = palette.colorDictionary[colorName] else { return }
        if color == palette.activeColor { return }
        palette.setActiveColor(color: color)
        fingerAppearances[finger] = .plain(color)
        if colorBall.isBasic {
            palette.colorScales[colorName] = 1.3
            palette.showSubColors(of: colorName)
            palette.selectedBasicColorName = colorName
        }
        palette.selectedColorName = colorName
    }

    private func resetColor() {
        let prev = palette.selectedBasicColorName
        if prev == "" { return }
        palette.colorScales[prev] = 1
        palette.hideSubColors(of: prev)
        palette.selectedBasicColorName = ""
    }

    private func recallColor(_ finger: FingerKind) {
        let name = palette.selectedColorName
        if name == "" { return }
        if let color = palette.colorDictionary[name] {
            fingerAppearances[finger] = .plain(color)
        }
        isEraserMode = false
    }

    /// 長押し判定（1 秒以上）
    func recordTime(isBegan: Bool) -> Bool {
        let now = Int(Date().timeIntervalSince1970 * 1000)
        if isBegan {
            clearTime = now
            return true
        }
        if clearTime > 0, now - clearTime > 1000 {
            clearTime = 0
            return true
        }
        return false
    }

    // MARK: - 座標共有（元アプリの ImmersiveView.onChange 群）

    private func watchCoordinateTransforms() {
        let session = coordinateTransforms.session

        if session.requestedTransform != lastRequestedTransform {
            lastRequestedTransform = session.requestedTransform
            if session.requestedTransform {
                captureFingerTipForAlignment()
            }
        }

        if session.matrixCount != lastMatrixCount {
            lastMatrixCount = session.matrixCount
            if session.matrixCount > 0, session.state == .getTransformMatrixHost,
                let next = nextIndexFingerTipPosition(session)
            {
                guideBallPosition = next
            }
        }

        if coordinateTransforms.affineMatrixs != lastAffineMatrixs {
            lastAffineMatrixs = coordinateTransforms.affineMatrixs
            initBallTransform = nil
            guideBallPosition = nil
        }
    }

    private func captureFingerTipForAlignment() {
        fingerSignal(true)
        Task { @MainActor in
            // 指を合わせる猶予の後、静止している間のサンプルを平均して位置を決める（ImmersiveRPCKit と同じ手順）
            try? await Task.sleep(for: Self.positioningDelay)
            let position = await captureStableFingerTipPosition()
            fingerSignal(false)
            let matrix = simd_float4x4(translation: position)
            guard let param = CoordinateTransforms.SetTransformParam.make(peerId: myHash, matrix: matrix) else { return }
            let result = rpc.run(sync: CoordinateTransformEntity.request(.setTransform(param), to: coordinateTransforms.session.otherPeerId))
            if case .failure(let e) = result {
                print("Failed to set transform: \(e)")
            }
            initBallTransform = matrix
        }
    }

    private func fingerSignal(_ flag: Bool) {
        fingerAppearances[.rightHand] = .metal(flag ? .gold : .silver)
    }

    /// ホスト側で、次に指を合わせる位置
    private func nextIndexFingerTipPosition(_ session: CoordinateTransforms.CoordinateSession) -> SIMD3<Float>? {
        guard session.isHost else { return nil }
        let base: simd_float4x4?
        if session.myPeerId == session.hostPeerId {
            base = session.A.first
        } else {
            base = session.B.first
        }
        guard let position = base?.translation3 else { return nil }
        let index = session.matrixCount - 1
        return position + (Self.guideOffsets.indices.contains(index) ? Self.guideOffsets[index] : .zero)
    }

    /// 1 点目を基準にした 2 点目以降の目安位置（ImmersiveRPCKit の CoordinateTransforms.guideOffsets と同じ）。
    /// 点が広がっているほど回転の誤差が小さくなるので、立方体の頂点に近い非共面の配置にしている
    private static let guideOffsets: [SIMD3<Float>] = {
        let d: Float = 0.3
        return [SIMD3(0, d, 0), SIMD3(d, 0, 0), SIMD3(0, 0, d), SIMD3(d, d, 0), SIMD3(0, d, d)]
    }()

    /// 指先を目標位置へ合わせるための猶予
    private static let positioningDelay: Duration = .seconds(2)
    /// 1 回の計測でサンプルを集める時間
    private static let samplingDuration: Duration = .seconds(1)
    /// サンプルを取る間隔（約 90Hz）
    private static let samplingInterval: Duration = .milliseconds(11)
    /// 手が動いていて計測をやり直す最大回数
    private static let maxSamplingAttempts = 3

    /// 右手人差し指の位置を一定時間集め、外れ値を除いた平均を返す。
    /// 手が動いていたら計測し直し、最後まで安定しなければいちばんばらつきの小さい結果を使う
    private func captureStableFingerTipPosition() async -> SIMD3<Float> {
        var best: (position: SIMD3<Float>, deviation: Float)?
        for _ in 0..<Self.maxSamplingAttempts {
            var samples: [SIMD3<Float>] = []
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Self.samplingDuration)
            while clock.now < deadline {
                samples.append(latestRightIndexFingerCoordinates.translation3)
                try? await Task.sleep(for: Self.samplingInterval)
            }
            guard let estimate = Self.robustMeanPosition(of: samples) else { continue }
            if best == nil || estimate.deviation < best!.deviation {
                best = (estimate.position, estimate.deviation)
            }
            if estimate.stable { break }
        }
        return best?.position ?? latestRightIndexFingerCoordinates.translation3
    }

    /// 成分ごとの中央値から 1 cm を超えて離れたサンプルを除いた平均と、そのばらつき。
    /// ばらつき 5 mm 以下で、7 割以上のサンプルが残れば静止していたとみなす
    private static func robustMeanPosition(of samples: [SIMD3<Float>]) -> (position: SIMD3<Float>, deviation: Float, stable: Bool)? {
        guard !samples.isEmpty else { return nil }
        func median(_ v: [Float]) -> Float {
            let s = v.sorted()
            let m = s.count / 2
            return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
        }
        let center = SIMD3(median(samples.map(\.x)), median(samples.map(\.y)), median(samples.map(\.z)))
        let inliers = samples.filter { simd_distance($0, center) <= 0.01 }
        guard !inliers.isEmpty else { return (center, 0, false) }
        let mean = inliers.reduce(.zero, +) / Float(inliers.count)
        let deviation = (inliers.reduce(0) { $0 + simd_distance_squared($1, mean) } / Float(inliers.count)).squareRoot()
        let stable = deviation <= 0.005 && Float(inliers.count) >= 0.7 * Float(samples.count)
        return (mean, deviation, stable)
    }

    // MARK: - 描画するシーンの組み立て

    private func buttonOffset(pressed: Bool, second: Bool) -> simd_float4x4 {
        simd_float4x4(translation: SIMD3(0, 0.006 - (pressed ? keyDownHeight : 0), second ? -0.025 : 0.025))
    }

    /// ベジェ編集の制御点の色（ControlInstance の色番号で引く。毎フレーム UIColor から変換しないよう事前に計算）
    private enum ControlColor: UInt32 { case gold, faded, end, line, selected, handle }
    private static let controlPalette: [SIMD4<Float>] = [
        UIColor.gold.linearRGBA,
        UIColor(red: 220 / 255, green: 220 / 255, blue: 220 / 255, alpha: 0.1).linearRGBA,
        UIColor(white: 0.95, alpha: 1).linearRGBA,  // 端点（アンカー）は不透明にして見やすく
        UIColor.blue.linearRGBA,
        UIColor.red.linearRGBA,
        UIColor.srgb(0.0168, 0.198, 1).linearRGBA,
    ]

    /// ストロークの点と制御点を置く GPU バッファ
    private let gpuStore = StrokeGPUStore()

    /// 1 本のストロークの制御点（端点の箱・ハンドルの線・ハンドルの球）を、ControlCategory ごとのリストにする
    private func makeControlInstances(_ stroke: BezierStroke, slot: Int) -> [[ControlInstance]] {
        var lists: [[ControlInstance]] = Array(repeating: [], count: ControlCategory.allCases.count)
        func put(
            _ center: SIMD3<Float>, _ size: Float, axis: SIMD3<Float> = .zero, _ color: ControlColor,
            metallic: Bool = false, unlit: Bool = false, sphere: Bool = false
        ) {
            let category: ControlCategory =
                Self.controlPalette[Int(color.rawValue)].w < 0.999
                ? .translucentBox  // 半透明は箱だけ
                : (sphere ? .opaqueSphere : .opaqueBox)
            lists[category.rawValue].append(
                ControlInstance(
                    center: center, size: size, axis: axis, color: color.rawValue,
                    metallic: metallic, unlit: unlit, slot: slot))
        }
        let appearances = canvas.controlAppearances
        for point in stroke.bezierPoints {
            guard let end = point.end else { continue }
            let endAppearance = appearances.isEmpty ? nil : appearances[ControlTarget(strokeId: stroke.uuid, pointId: point.uuid, type: .end)]
            switch endAppearance {
            case .selectedEnd?, .selectedHandle?: put(end, 0.022, .gold, metallic: true)
            case .faded?: put(end, 0.02, .faded, metallic: true)
            case nil: put(end, 0.02, .end, metallic: true)
            }
            guard let sc = point.startControl, let ec = point.endControl else { continue }
            let len = simd_distance(end, ec) * 2
            if len > .ulpOfOne, simd_distance_squared(sc, end) > 0 {
                put(end, 0.001, axis: normalize(sc - end) * len, .line, unlit: true)
            }
            for (type, p) in [(ControlPointType.startControl, sc), (.endControl, ec)] {
                let a = appearances.isEmpty ? nil : appearances[ControlTarget(strokeId: stroke.uuid, pointId: point.uuid, type: type)]
                switch a {
                case .selectedHandle?, .selectedEnd?: put(p, 0.01, .selected, metallic: true, sphere: true)
                case .faded?: put(p, 0.002, .faded, metallic: true)
                case nil: put(p, 0.01, .handle, sphere: true)
                }
            }
        }
        return lists
    }

    private func buildSnapshot() -> RenderSnapshot {
        var snapshot = RenderSnapshot()
        let lib = ModelLibrary.shared

        func add(_ shape: DrawShape, _ transform: simd_float4x4, _ color: UIColor, metallic: Bool = false, unlit: Bool = false) {
            snapshot.items.append(DrawItem(shape: shape, transform: transform, color: color.linearRGBA, metallic: metallic, unlit: unlit))
        }
        func add(_ shape: DrawShape, _ transform: simd_float4x4, _ color: SIMD4<Float>, metallic: Bool = false, unlit: Bool = false) {
            snapshot.items.append(DrawItem(shape: shape, transform: transform, color: color, metallic: metallic, unlit: unlit))
        }
        func addModel(_ model: GPUModel?, _ transform: simd_float4x4, fallback: DrawShape = .box, fallbackColor: UIColor = .lightGray) {
            if let model {
                for mesh in model.meshes {
                    snapshot.items.append(DrawItem(shape: .mesh(mesh), transform: transform, color: mesh.baseColor))
                }
            } else {
                add(fallback, transform * simd_float4x4(scale: SIMD3(repeating: 0.04)), fallbackColor)
            }
        }
        func sphere(_ center: SIMD3<Float>, _ radius: Float) -> simd_float4x4 {
            simd_float4x4(translation: center, rotation: simd_quatf(angle: 0, axis: [0, 1, 0]), scale: SIMD3(repeating: radius))
        }

        // ストローク（点は共有の GPU バッファに置き、変わったときだけ書き直す）
        // ベジェ編集中は、制御点もストロークごとに作り置きし、ストロークか見た目（選択状態）が変わったときだけ作り直す
        let controlStrokes = canvas.isControlMode ? Set(canvas.strokes.map(ObjectIdentifier.init)) : []
        if !canvas.isControlMode { gpuStore.releaseAllControls() }
        gpuStore.beginTick()
        snapshot.strokes.reserveCapacity(canvas.strokes.count + canvas.tmpStrokes.count)
        for stroke in canvas.strokes + canvas.tmpStrokes {
            guard let entry = gpuStore.entry(for: stroke, makeGeometry: { Self.makeStrokeGeometry(stroke, slot: $0) }) else { continue }
            if controlStrokes.contains(ObjectIdentifier(stroke)) {
                gpuStore.updateControls(entry, key: [stroke.version, canvas.controlAppearanceRevisions[stroke.uuid] ?? 0]) {
                    makeControlInstances(stroke, slot: entry.slot)
                }
            }
            // ベジェ編集中もストロークは不透明のまま（制御点は手前に重ねて描くので隠れない）
            let color = stroke.activeColor.linearRGBA
            let item = StrokeDrawItem(
                slot: entry.slot, pointRange: entry.pointRange, segmentRange: entry.segmentRange,
                maxRadius: stroke.maxRadius, center: entry.center,
                transform: stroke.rootTransform, color: color, controlRanges: entry.controlRanges)
            snapshot.strokes.append(item)
            gpuStore.setInfo(item.info, slot: entry.slot)
        }
        gpuStore.endTick()
        snapshot.drawControls = canvas.isControlMode
        snapshot.shared = SharedBuffers(
            points: gpuStore.points.buffer,
            pointCount: gpuStore.points.highWater,
            segments: gpuStore.segments.buffer,
            segmentCount: gpuStore.segments.highWater,
            controls: gpuStore.controls.map(\.buffer),
            controlCounts: gpuStore.controls.map(\.highWater),
            strokeInfo: gpuStore.infoBuffer,
            slotCount: gpuStore.slotCount,
            controlPalette: Self.controlPalette
        )

        // 読み込み中のストロークを囲む箱
        if canvas.isBoundingBoxVisible, !canvas.tmpStrokes.isEmpty {
            add(.box, canvas.boundingBoxTransform * simd_float4x4(scale: canvas.boundingBoxSize), UIColor(red: 192 / 255, green: 192 / 255, blue: 192 / 255, alpha: 0.5), metallic: true)
            snapshot.items[snapshot.items.count - 1].drawLast = true
        }

        // 色のパレット
        if palette.isEnabled {
            for id in palette.activeColorIDs {
                guard let p = palette.colorPositions[id], let color = palette.colorDictionary[id] else { continue }
                add(.sphere, sphere(p, ColorPalette.ballRadius * (palette.colorScales[id] ?? 1)), color)
            }
            for tool in palette.toolBalls {
                guard let p = palette.toolPositions[tool.id] else { continue }
                if tool.isEraser {
                    add(.sphere, sphere(p, palette.toolRadius(tool.id)), UIColor(white: 0.9, alpha: 0.3), metallic: true)
                } else {
                    add(.sphere, sphere(p, palette.toolRadius(tool.id)), UIColor(white: 0.5, alpha: 1))
                }
            }
        }

        // 保存・読み込みボタン
        if let plate = plateTransform {
            addModel(lib.board, plate, fallbackColor: UIColor(white: 0.85, alpha: 1))
            let b1 = plate * buttonOffset(pressed: isButtonPressed, second: false)
            addModel(lib.button, b1)
            let saveIcon =
                isButtonPressed
                ? simd_float4x4(translation: [0, 0.014, 0], rotation: simd_quatf(angle: .pi / 2, axis: [1, 0, 0]), scale: .one)
                : simd_float4x4(translation: [0, 0.004, 0])
            addModel(lib.save, b1 * saveIcon, fallbackColor: .systemBlue)
            let b2 = plate * buttonOffset(pressed: isButton2Pressed, second: true)
            addModel(lib.button2, b2)
            let loupe =
                isButton2Pressed
                ? simd_float4x4(translation: [0, 0.0165, 0], rotation: simd_quatf(angle: .pi / 2, axis: [1, 0, 0]), scale: .one)
                : simd_float4x4(translation: [0, 0.0065, 0])
            let film =
                isButton2Pressed
                ? simd_float4x4(translation: [0, 0.0155, -0.005], rotation: simd_quatf(angle: 75 * .pi / 180, axis: [1, 0, 0]), scale: .one)
                : simd_float4x4(translation: [0, 0.0055, 0])
            addModel(lib.importLoupe, b2 * loupe, fallbackColor: .systemOrange)
            addModel(lib.importFilm, b2 * film, fallbackColor: .systemOrange)
        }
        if let m = modeTransforms["draw"] { addModel(lib.draw, m, fallbackColor: .systemYellow) }
        if let m = modeTransforms["edit"] { addModel(lib.edit, m, fallbackColor: .systemYellow) }
        if let m = modeTransforms["bezier"] { addModel(lib.bezier, m, fallbackColor: .systemYellow) }

        // 指先の球
        if stylus.isConnected {
            if let aim = stylus.aimTransform, let a = fingerAppearances[.stylus] {
                add(.sphere, sphere(aim.translation3, a.radius), a.color, metallic: a.metallic)
            }
        } else if rightHand != nil, let a = fingerAppearances[.rightHand] {
            add(.sphere, sphere(latestRightIndexFingerCoordinates.translation3, a.radius), a.color, metallic: a.metallic)
        }

        // 座標共有の目印
        if let m = initBallTransform {
            let p = m.translation3
            add(.sphere, sphere(p, 0.02), .cyan, metallic: true)
            add(.box, simd_float4x4(translation: p + [0, 0, 0.05], rotation: simd_quatf(angle: 0, axis: [0, 1, 0]), scale: SIMD3(0.004, 0.004, 0.1)), .blue, metallic: true)
            add(.box, simd_float4x4(translation: p + [0, 0.05, 0], rotation: simd_quatf(angle: 0, axis: [0, 1, 0]), scale: SIMD3(0.004, 0.1, 0.004)), .green, metallic: true)
            add(.box, simd_float4x4(translation: p + [0.05, 0, 0], rotation: simd_quatf(angle: 0, axis: [0, 1, 0]), scale: SIMD3(0.1, 0.004, 0.004)), .red, metallic: true)
        }
        if let g = guideBallPosition {
            add(.sphere, sphere(g, 0.02), UIColor(red: 0, green: 1, blue: 0, alpha: 0.4), metallic: true)
        }
        return snapshot
    }

    /// ベジェがあれば区間の制御点だけを GPU に置き（曲線は GPU で復元する）、なければ点を置く
    private static func makeStrokeGeometry(_ stroke: BezierStroke, slot: Int) -> StrokeGeometry {
        let slotBits = Float(bitPattern: UInt32(slot))
        let beziers = stroke.bezierPoints.beziers
        if !beziers.isEmpty {
            return .bezier(
                beziers.map {
                    BezierSegment(p0: SIMD4($0[0], slotBits), p1: SIMD4($0[1], 0), p2: SIMD4($0[2], 0), p3: SIMD4($0[3], 0))
                })
        }
        return .points(makeStrokeVertices(stroke, slot: slot))
    }

    /// ストロークの点を GPU 用にする（w にストロークの番号を入れる）
    private static func makeStrokeVertices(_ stroke: BezierStroke, slot: Int) -> [StrokeVertex] {
        let points = stroke.points
        guard points.count >= 2 else { return [] }
        let slotBits = Float(bitPattern: UInt32(slot))
        var vertices: [StrokeVertex] = []
        vertices.reserveCapacity(points.count)
        for i in 0..<points.count {
            let prev = points[max(i - 1, 0)]
            let next = points[min(i + 1, points.count - 1)]
            var tangent = next - prev
            if length(tangent) < 1e-7 { tangent = SIMD3(1, 0, 0) }
            vertices.append(StrokeVertex(positionRadius: SIMD4(points[i], stroke.radius(at: i)), tangent: SIMD4(normalize(tangent), slotBits)))
        }
        return vertices
    }
}

extension CoordinateTransforms.SetTransformParam {
    /// ImmersiveRPCKit の SetTransformParam は外部から init できないため、Codable 経由で作る
    static func make(peerId: Int, matrix: simd_float4x4) -> Self? {
        struct Shape: Encodable {
            let peerId: Int
            let matrix: simd_float4x4
        }
        guard let data = try? JSONEncoder().encode(Shape(peerId: peerId, matrix: matrix)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
