//
//  PaintingCanvas.swift
//  SpatialPaintingMetal
//
//  ストロークの保持と編集。spatial-painting-rpc の PaintingCanvas と同じ処理を Entity なしで行う。
//

import Foundation
import simd
import UIKit

struct IndividualStroke {
    var currentStroke: BezierStroke?
    var currentPosition: SIMD3<Float> = .zero
    var isFirstStroke: Bool = true
    var activeColor: UIColor = .white
    var maxRadius: Float = 1E-2
}

/// ベジェの端点・ハンドルを指す
struct ControlTarget: Hashable {
    let strokeId: UUID
    let pointId: UUID
    let type: ControlPointType
}

/// ベジェ編集用オブジェクトの見た目（元アプリでの ModelComponent の差し替えに相当）
enum ControlAppearance {
    /// 選択中の端点（金色の箱）
    case selectedEnd
    /// 選択中のハンドル（赤い球）
    case selectedHandle
    /// 選択が外れた後（薄い箱）
    case faded
}

/// ストロークを指で消すための当たり判定（元アプリの "clear" エンティティ）
struct EraserCollider {
    let strokeId: UUID
    let position: SIMD3<Float>
    /// collider.usdz (10 x 10 x 10) を 0.0025 倍した箱の半分
    static let halfExtent: Float = 0.0125
}

@MainActor
@Observable
final class PaintingCanvas {
    var strokes: [BezierStroke] = []
    var tmpStrokes: [BezierStroke] = []
    var movingStrokes: [BezierStroke] = []

    /// 指で消すための当たり判定
    var eraserColliders: [EraserCollider] = []

    // MARK: ベジェ編集
    var selectedBezier: ControlTarget?
    var isBezierSelected: Bool = false
    var selectedBezierPosition: SIMD3<Float> = .zero
    var controlAppearances: [ControlTarget: ControlAppearance] = [:] {
        didSet {
            // 見た目が変わった制御点のストロークだけ番号を進める（そのストロークの描画データだけ作り直す）
            for (target, appearance) in controlAppearances where oldValue[target] != appearance {
                controlAppearanceRevisions[target.strokeId, default: 0] &+= 1
            }
            for target in oldValue.keys where controlAppearances[target] == nil {
                controlAppearanceRevisions[target.strokeId, default: 0] &+= 1
            }
        }
    }
    /// ストロークごとの、制御点の見た目が変わった回数
    private(set) var controlAppearanceRevisions: [UUID: Int] = [:]

    // MARK: 読み込み中ストロークのバウンディングボックス
    var tmpBoundingBox: BoundingBoxCube = BoundingBoxCube()
    var boundingBoxCenter: SIMD3<Float> = .zero
    var boundingBoxSize: SIMD3<Float> = SIMD3<Float>(repeating: 0.1)
    var boundingBoxTranslation: SIMD3<Float> = .zero
    var boundingBoxRotation: simd_quatf = simd_quatf(angle: 0, axis: [0, 1, 0])
    var boundingBoxScale: SIMD3<Float> = .one
    var isBoundingBoxVisible: Bool = false

    var boundingBoxTransform: simd_float4x4 {
        simd_float4x4(translation: boundingBoxTranslation, rotation: boundingBoxRotation, scale: boundingBoxScale)
    }

    /// UUID : UserId
    var individualStrokeDic: [UUID: IndividualStroke] = [:]

    var isControlMode: Bool = false

    /// 描画に変化があったことを Renderer に伝える番号
    private(set) var revision: Int = 0
    func touch() { revision &+= 1 }

    func reset() {
        strokes.removeAll()
        eraserColliders.removeAll()
        touch()
    }

    func setActiveColor(userId: UUID, color: UIColor) {
        var s = individualStrokeDic[userId] ?? IndividualStroke()
        s.activeColor = color
        individualStrokeDic[userId] = s
    }

    func setMaxRadius(userId: UUID, radius: Float) {
        var s = individualStrokeDic[userId] ?? IndividualStroke()
        s.maxRadius = radius
        individualStrokeDic[userId] = s
    }

    // MARK: - ベジェ選択

    func setSelectedBezier(_ target: ControlTarget) {
        selectedBezier = target
        isBezierSelected = true
        selectedBezierPosition = position(of: target) ?? .zero
    }

    func setIsBezierSelected(_ isSelected: Bool) {
        isBezierSelected = isSelected
    }

    func setSelectedBezierPosition(_ position: SIMD3<Float>) {
        selectedBezierPosition = position
    }

    func position(of target: ControlTarget) -> SIMD3<Float>? {
        strokes.first(where: { $0.uuid == target.strokeId })?
            .bezierPoints.first(where: { $0.uuid == target.pointId })?
            .position(of: target.type)
    }

    // MARK: - ストロークの描画

    /// 連続する点の間がこの距離（m）より離れたら、手の位置が飛んだとみなして別のストロークにする
    static let strokeJumpThreshold: Float = 0.1

    func isStrokeJump(userId: UUID, to position: SIMD3<Float>) -> Bool {
        guard let s = individualStrokeDic[userId], s.currentStroke != nil else { return false }
        return length(position - s.currentPosition) > Self.strokeJumpThreshold
    }

    func addPoint(_ strokeId: UUID, _ position: SIMD3<Float>, userId: UUID) {
        var individual = individualStrokeDic[userId] ?? IndividualStroke()

        if individual.isFirstStroke {
            individual.isFirstStroke = false
            individualStrokeDic[userId] = individual
            return
        }

        let distance = length(position - individual.currentPosition)
        individual.currentPosition = position
        if distance > Self.strokeJumpThreshold {
            individual.currentStroke = nil
            individualStrokeDic[userId] = individual
            return
        }

        if individual.currentStroke == nil {
            let stroke = BezierStroke(uuid: strokeId)
            stroke.setActiveColor(color: individual.activeColor)
            stroke.setMaxRadius(radius: individual.maxRadius)
            stroke.isFaceCullingEnabled = isControlMode
            individual.currentStroke = stroke
            strokes.append(stroke)
        }

        if let previous = individual.currentStroke?.points.last, length(position - previous) < 1E-9 {
            individualStrokeDic[userId] = individual
            return
        }

        individual.currentStroke?.points.append(position)
        individual.currentStroke?.updateMesh()
        individualStrokeDic[userId] = individual
        touch()
    }

    func addBezierStrokePoints(userId: UUID, bezierPoints: [BezierControlPoint]) {
        guard let stroke = individualStrokeDic[userId]?.currentStroke else { return }
        stroke.bezierPoints = bezierPoints
    }

    func individualPoints2Bezier(userId: UUID) -> BezierStroke? {
        guard let stroke = individualStrokeDic[userId]?.currentStroke else { return nil }
        stroke.bezierPoints = points2Beziers(strokeId: stroke.uuid, points: stroke.points)
        return stroke
    }

    func finishStroke(_ userId: UUID) {
        guard var individual = individualStrokeDic[userId], let stroke = individual.currentStroke else { return }

        if stroke.points.count < 8 {
            strokes.removeAll { $0.uuid == stroke.uuid }
            individual.currentStroke = nil
            individualStrokeDic[userId] = individual
            touch()
            return
        }
        stroke.updateMesh()
        addEraserColliders(for: stroke)
        individual.currentStroke = nil
        individualStrokeDic[userId] = individual
        touch()
    }

    private func addEraserColliders(for stroke: BezierStroke, points: [SIMD3<Float>]? = nil) {
        for (i, p) in (points ?? stroke.points).enumerated() where i % 5 == 0 {
            eraserColliders.append(EraserCollider(strokeId: stroke.uuid, position: p))
        }
    }

    func removeStroke(strokeId: UUID) {
        strokes.removeAll { $0.uuid == strokeId }
        eraserColliders.removeAll { $0.strokeId == strokeId }
        touch()
    }

    // MARK: - ベジェ編集モード

    func setIsControlMode(_ isControlMode: Bool) {
        if self.isControlMode == isControlMode { return }
        self.isControlMode = isControlMode
        for stroke in strokes {
            if isControlMode {
                stroke.updateMeshEnableFaceCulling()
            } else {
                stroke.updateMeshDisableFaceCulling()
            }
        }
        touch()
    }

    func moveControlPoint(strokeId: UUID, controlPointId: UUID, controlType: ControlPointType, newPosition: SIMD3<Float>) {
        for stroke in strokes where stroke.uuid == strokeId {
            stroke.bezierPoints.add(pointId: controlPointId, point: newPosition, pn: controlType)
            stroke.updateMesh()
        }
        touch()
    }

    func finishControlPoint(strokeId: UUID, controlPointId: UUID) {
        for stroke in strokes where stroke.uuid == strokeId {
            eraserColliders.removeAll { $0.strokeId == stroke.uuid }
            addEraserColliders(for: stroke)
        }
        touch()
    }

    func addBezierStrokes(_ strokes: [BezierStroke]) {
        for stroke in strokes { addBezierStroke(stroke) }
    }

    func addBezierStroke(_ stroke: BezierStroke) {
        let newStroke = BezierStroke(uuid: stroke.uuid)
        newStroke.maxRadius = stroke.maxRadius
        newStroke.setActiveColor(color: stroke.activeColor)
        newStroke.bezierPoints = stroke.bezierPoints
        newStroke.isFaceCullingEnabled = isControlMode
        newStroke.updateMesh()
        addEraserColliders(for: newStroke, points: stroke.points)
        strokes.append(newStroke)
        touch()
    }
}

// MARK: - 一時ストローク（ファイルからの読み込み・ストロークの移動）

extension PaintingCanvas {
    func addTmpStrokes(_ strokes: [BezierStroke]) {
        if strokes.isEmpty { return }
        for stroke in strokes { addTmpStroke(stroke) }

        generateBoundingBox()
        generateInputTargetEntity()

        for stroke in tmpStrokes {
            stroke.bezierPoints = points2Beziers(strokeId: stroke.uuid, points: stroke.points)
        }
        isBoundingBoxVisible = true
        updateTmpStrokeTransforms()
    }

    private func generateInputTargetEntity() {
        let minC = tmpBoundingBox.corners[.minXMinYMinZ]!
        let maxC = tmpBoundingBox.corners[.maxXMaxYMaxZ]!
        boundingBoxSize = maxC - minC
        boundingBoxCenter = tmpBoundingBox.center
        boundingBoxTranslation = boundingBoxCenter
        boundingBoxRotation = simd_quatf(angle: 0, axis: [0, 1, 0])
        boundingBoxScale = .one
    }

    func addTmpStroke(_ stroke: BezierStroke) {
        let newStroke = BezierStroke(uuid: stroke.uuid, originalMaxRadius: stroke.originalMaxRadius)
        newStroke.maxRadius = stroke.maxRadius
        newStroke.setActiveColor(color: stroke.activeColor)
        newStroke.points = stroke.points
        newStroke.bezierPoints = points2Beziers(strokeId: stroke.uuid, points: stroke.points)
        newStroke.updateMesh()
        tmpStrokes.append(newStroke)
    }

    /// バウンディングボックスの変換を一時ストロークへ反映する
    func updateTmpStrokeTransforms() {
        let parent = boundingBoxTransform * simd_float4x4(translation: -boundingBoxCenter)
        for stroke in tmpStrokes {
            stroke.rootTransform = parent
        }
        touch()
    }

    var boundingBoxOBB: OrientedBox {
        OrientedBox(transform: boundingBoxTransform, halfExtents: boundingBoxSize * 0.5)
    }

    func confirmTmpStrokes() {
        if tmpStrokes.isEmpty { return }
        var newStrokes: [BezierStroke] = []
        for stroke in tmpStrokes {
            let worldPoints = stroke.points.map { stroke.rootTransform.transformPoint($0) }
            let uuid = UUID()
            let newStroke = BezierStroke(uuid: uuid, originalMaxRadius: stroke.originalMaxRadius)
            newStroke.maxRadius = stroke.maxRadius
            newStroke.setActiveColor(color: stroke.activeColor)
            newStroke.points = worldPoints
            newStroke.bezierPoints = points2Beziers(strokeId: uuid, points: worldPoints)
            newStroke.isFaceCullingEnabled = isControlMode
            newStroke.updateMesh()
            strokes.append(newStroke)
            addEraserColliders(for: newStroke, points: worldPoints)
            newStrokes.append(newStroke)
        }
        tmpStrokes = newStrokes
        touch()
    }

    func clearTmpStrokes() {
        tmpStrokes.removeAll()
        isBoundingBoxVisible = false
        boundingBoxRotation = simd_quatf(angle: 0, axis: [0, 1, 0])
        boundingBoxScale = .one
        touch()
    }

    func addMovingStrokes(_ stroke: BezierStroke) {
        movingStrokes.append(stroke)
    }

    func clearMovingStrokes() {
        movingStrokes.removeAll()
    }

    func confirmMovingStrokes() -> Bool {
        if movingStrokes.isEmpty { return false }
        confirmTmpStrokes()
        movingStrokes.removeAll()
        return true
    }

    func changeColorOfMovingStrokes(_ color: UIColor) {
        if movingStrokes.isEmpty { return }
        for stroke in tmpStrokes {
            stroke.setActiveColor(color: color)
            stroke.updateMesh(false)
        }
        touch()
    }

    func changeLineWidthOfMovingStrokes(_ lineWidth: Float) {
        if movingStrokes.isEmpty { return }
        for stroke in tmpStrokes {
            stroke.maxRadius = lineWidth
            stroke.updateMesh(false)
        }
        touch()
    }

    struct BoundingBoxCube {
        enum Corner: Int, CaseIterable {
            case minXMinYMinZ, maxXMinYMinZ, minXMaxYMinZ, maxXMaxYMinZ
            case minXMinYMaxZ, maxXMinYMaxZ, minXMaxYMaxZ, maxXMaxYMaxZ
        }

        let corners: [Corner: SIMD3<Float>]

        init() {
            corners = Dictionary(uniqueKeysWithValues: Corner.allCases.map { ($0, SIMD3<Float>.zero) })
        }

        init(corners: [Corner: SIMD3<Float>]) {
            self.corners = corners
        }

        var center: SIMD3<Float> {
            corners.values.reduce(SIMD3<Float>.zero, +) / Float(corners.count)
        }
    }

    private func generateBoundingBox() {
        guard !tmpStrokes.isEmpty else { return }
        var minP = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for stroke in tmpStrokes {
            for p in stroke.points {
                minP = simd_min(minP, p)
                maxP = simd_max(maxP, p)
            }
        }
        tmpBoundingBox = BoundingBoxCube(corners: [
            .minXMinYMinZ: SIMD3(minP.x, minP.y, minP.z),
            .maxXMinYMinZ: SIMD3(maxP.x, minP.y, minP.z),
            .minXMaxYMinZ: SIMD3(minP.x, maxP.y, minP.z),
            .maxXMaxYMinZ: SIMD3(maxP.x, maxP.y, minP.z),
            .minXMinYMaxZ: SIMD3(minP.x, minP.y, maxP.z),
            .maxXMinYMaxZ: SIMD3(maxP.x, minP.y, maxP.z),
            .minXMaxYMaxZ: SIMD3(minP.x, maxP.y, maxP.z),
            .maxXMaxYMaxZ: SIMD3(maxP.x, maxP.y, maxP.z),
        ])
    }
}
