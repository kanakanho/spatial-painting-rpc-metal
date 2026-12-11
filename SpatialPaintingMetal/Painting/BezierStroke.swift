//
//  BezierStroke.swift
//  SpatialPaintingMetal
//
//  1 本のストローク。spatial-painting-rpc の BezierStroke と同じ振る舞いを、
//  RealityKit の Entity を使わずに値として持つ。描画は Renderer がこの値から行う。
//

import Foundation
import UIKit
import simd

/// ベジェ制御点の種類（JSON のキーは元アプリと同じ）
enum ControlPointType: CaseIterable, Codable, Sendable {
    case end
    case startControl
    case endControl
}

@MainActor
final class BezierStroke {
    let uuid: UUID

    var activeColor: UIColor = .red {
        didSet { version &+= 1 }
    }

    func setActiveColor(color: UIColor) {
        activeColor = color
    }

    /// ベジェ編集中は線の内側を見せる（元アプリの faceCulling = .front 相当）
    var isFaceCullingEnabled: Bool = false {
        didSet { version &+= 1 }
    }

    /// ストロークを構成する点（ローカル座標）。
    /// ベジェがあるストロークは描画では使わず（曲線は GPU で復元する）、保存・送信・消しゴムの当たり判定で
    /// 読まれたときに、ベジェから作り直す
    var points: [SIMD3<Float>] {
        get {
            rebuildPointsIfNeeded()
            return storedPoints
        }
        set {
            storedPoints = newValue
            pointsNeedRebuild = false
            cachedBounds = nil
        }
    }
    private var storedPoints: [SIMD3<Float>] = []
    private var pointsNeedRebuild = false

    /// 描いている途中の点を足す（配列を写さずに足す）
    func appendPoint(_ point: SIMD3<Float>) {
        rebuildPointsIfNeeded()
        storedPoints.append(point)
        cachedBounds = nil
    }

    /// `points` を囲む箱（点が変わるまで覚えておく）
    var pointBounds: AxisAlignedBounds? {
        rebuildPointsIfNeeded()
        if cachedBounds == nil { cachedBounds = AxisAlignedBounds(storedPoints) }
        return cachedBounds
    }
    private var cachedBounds: AxisAlignedBounds?

    /// 曲線を点にするときの、ベジェ 1 区間あたりの点の数（Shaders.metal の bezierResolution と同じ）
    nonisolated static let curveResolution = 16

    private func rebuildPointsIfNeeded() {
        guard pointsNeedRebuild else { return }
        pointsNeedRebuild = false
        cachedBounds = nil
        storedPoints = beziers2Points(beziers: bezierPoints.beziers, resolution: Self.curveResolution)
        if let last = storedPoints.last {
            storedPoints.append(last)
        }
    }

    /// 線の最大半径
    var maxRadius: Float = 1E-2

    func setMaxRadius(radius: Float) {
        maxRadius = radius
    }

    var bezierPoints: [BezierControlPoint] = [] {
        didSet { version &+= 1 }
    }

    /// 元の maxRadius
    var originalMaxRadius: Float { 1E-2 }

    /// ローカル → ワールド（読み込み中の一時ストロークではバウンディングボックスに追従する）
    var rootTransform: simd_float4x4 = .identity4x4

    /// 描画用データの更新を検知するための番号
    private(set) var version: Int = 0

    /// GPU 上の領域（StrokeGPUStore が管理する）
    var gpuEntry: StrokeGPUEntry?

    init(uuid: UUID, originalMaxRadius: Float = 1E-2) {
        self.uuid = uuid
        self.maxRadius = originalMaxRadius
    }

    init(uuid: UUID, points: [SIMD3<Float>], color: UIColor, maxRadius: Float) {
        self.uuid = uuid
        self.points = points
        self.activeColor = color
        self.maxRadius = maxRadius
    }

    /// 通信・ファイル保存用のデータから生成する
    convenience init(data: BezierStrokeData) {
        self.init(uuid: data.uuid, points: data.points, color: data.color.uiColor, maxRadius: data.maxRadius)
        self.bezierPoints = data.bezierPoints.map { BezierControlPoint(data: $0) }
    }

    func markDirty() { version &+= 1 }

    func updateMaxRadiusAndRemesh(scaleFactor: Float) {
        let scaled = originalMaxRadius * scaleFactor
        let radiusCap: Float = 3.0 * originalMaxRadius
        let radiusFloor: Float = 0.3 * originalMaxRadius
        maxRadius = min(max(scaled, radiusFloor), radiusCap)
        updateMesh(false)
    }

    /// 描画データを更新する。`flag` のときベジェが変わったものとして、点は次に読まれたときに作り直す
    /// （描画はベジェから GPU で曲線を復元するので、ここでは点を計算しない）
    func updateMesh(_ flag: Bool = true) {
        if flag, bezierPoints.count >= 2 {
            pointsNeedRebuild = true
        }
        version &+= 1
    }

    /// 各点の太さ（元アプリのメッシュ生成と同じ式）
    func radius(at index: Int) -> Float {
        if index == 0 || index + 1 == points.count { return 0 }
        let diff = points[index] - points[index - 1]
        let len = length(diff)
        guard len > 0 else { return maxRadius }
        return maxRadius * powf(clampValue(maxRadius / len, min: 0, max: 1), 0.3)
    }

    /// 通信・ファイル保存用のデータ
    var data: BezierStrokeData {
        BezierStrokeData(
            uuid: uuid,
            points: points,
            color: .init(activeColor),
            maxRadius: maxRadius,
            bezierPoints: bezierPoints.map(\.data)
        )
    }

    /// 座標変換を適用した送信用のデータ
    ///
    /// - Note: `points` には root の transform とアフィン変換を、`bezierPoints` にはアフィン変換のみを適用する
    func transferData(affine: simd_float4x4) -> BezierStrokeData {
        var data = self.data
        data.points = points.map { matmul4x4x3x1(affine, rootTransform.transformPoint($0)) }
        data.bezierPoints = data.bezierPoints.map { $0.applying(affine) }
        return data
    }
}

/// ベジェの制御点（端点 + 前後のハンドル）
@MainActor
final class BezierControlPoint {
    let uuid: UUID
    let strokeId: UUID

    var end: SIMD3<Float>?
    var startControl: SIMD3<Float>?
    var endControl: SIMD3<Float>?

    init(strokeId: UUID, pointId: UUID = UUID()) {
        self.strokeId = strokeId
        self.uuid = pointId
    }

    convenience init(data: BezierPointData) {
        self.init(strokeId: data.strokeId, pointId: data.uuid)
        end = data.end
        startControl = data.startControl
        endControl = data.endControl
    }

    var data: BezierPointData {
        BezierPointData(uuid: uuid, strokeId: strokeId, end: end, startControl: startControl, endControl: endControl)
    }

    func position(of type: ControlPointType) -> SIMD3<Float>? {
        switch type {
        case .end: return end
        case .startControl: return startControl
        case .endControl: return endControl
        }
    }

    /// 点を設定する（ハンドルは端点を中心に点対称に動く）
    func add(point: SIMD3<Float>, pn: ControlPointType) {
        guard let end = end else {
            if pn == .end { self.end = point }
            return
        }
        switch pn {
        case .endControl:
            endControl = point
            startControl = end + (end - point)
        case .startControl:
            startControl = point
            endControl = end + (end - point)
        case .end:
            let diff = end - point
            self.end = point
            if let s = startControl, let e = endControl {
                startControl = s - diff
                endControl = e - diff
            }
        }
    }
}

@MainActor
extension [BezierControlPoint] {
    /// 隣り合う 2 点から 3 次ベジェの 4 点を作る
    var beziers: [[SIMD3<Float>]] {
        guard count >= 2 else { return [] }
        var result: [[SIMD3<Float>]] = []
        for i in 0..<(count - 1) {
            let list = [self[i].end, self[i].endControl, self[i + 1].startControl, self[i + 1].end].compactMap { $0 }
            if list.count == 4 { result.append(list) }
        }
        return result
    }

    func add(pointId: UUID, point: SIMD3<Float>, pn: ControlPointType) {
        first(where: { $0.uuid == pointId })?.add(point: point, pn: pn)
    }

    func transferData(affine: simd_float4x4) -> [BezierPointData] {
        map { $0.data.applying(affine) }
    }
}

/// 点列にベジェをフィットさせて制御点にする
@MainActor
func points2Beziers(strokeId: UUID, points: [SIMD3<Float>], maxError: Float = 0.0001) -> [BezierControlPoint] {
    let fitted = BezierFitter.fitCurve(points: points, maxError: maxError)
    guard fitted.count >= 3, let end = fitted.first?[0], let endControl = fitted.first?[1] else { return [] }
    var result: [BezierControlPoint] = []
    let start = BezierControlPoint(strokeId: strokeId)
    start.add(point: end, pn: .end)
    start.add(point: endControl, pn: .endControl)
    result.append(start)
    for segment in fitted {
        let p = BezierControlPoint(strokeId: strokeId)
        p.add(point: segment[3], pn: .end)
        p.add(point: segment[2], pn: .startControl)
        result.append(p)
    }
    return result
}

extension BezierStrokeData.ColorComponents {
    init(_ color: UIColor) {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        self = .hsba(SIMD4<Float>(Float(h), Float(s), Float(b), Float(a)))
    }

    var uiColor: UIColor {
        switch self {
        case .hsba(let c):
            return UIColor(hue: CGFloat(c.x), saturation: CGFloat(c.y), brightness: CGFloat(c.z), alpha: CGFloat(c.w))
        case .rgba(let c):
            return UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: CGFloat(c.w))
        }
    }
}

@MainActor
extension Array where Element == BezierStroke {
    func removingShortStrokes(minPoints: Int = 3) -> [BezierStroke] {
        filter { $0.points.count >= minPoints }
    }
}
