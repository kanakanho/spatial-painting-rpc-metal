//
//  BezierStrokeData.swift
//  SpatialPaintingMetal
//
//  通信・ファイル保存用のデータ（spatial-painting-rpc と同じ JSON 形式）
//

import Foundation
import simd

/// ベジェの制御点（端点 + 前後のハンドル）
///
/// 描画・編集・通信・ファイル保存のすべてでこの値を使う。
/// JSON のキーは spatial-painting-rpc の保存形式と同じなので、元のアプリで保存したファイルも読める。
struct BezierControlPoint: Codable, Sendable {
    let uuid: UUID
    let strokeId: UUID
    var end: SIMD3<Float>?
    var startControl: SIMD3<Float>?
    var endControl: SIMD3<Float>?

    init(strokeId: UUID, pointId: UUID = UUID()) {
        self.strokeId = strokeId
        self.uuid = pointId
    }

    func position(of type: ControlPointType) -> SIMD3<Float>? {
        switch type {
        case .end: return end
        case .startControl: return startControl
        case .endControl: return endControl
        }
    }

    /// 点を設定する（ハンドルは端点を中心に点対称に動く）
    mutating func add(point: SIMD3<Float>, pn: ControlPointType) {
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

    /// 全ての点にアフィン変換を適用する
    func applying(_ affine: simd_float4x4) -> BezierControlPoint {
        var point = self
        point.end = end.map { affine.transformPoint($0) }
        point.startControl = startControl.map { affine.transformPoint($0) }
        point.endControl = endControl.map { affine.transformPoint($0) }
        return point
    }
}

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

    /// `pointId` の制御点の点を設定する
    mutating func add(pointId: UUID, point: SIMD3<Float>, pn: ControlPointType) {
        guard let i = firstIndex(where: { $0.uuid == pointId }) else { return }
        self[i].add(point: point, pn: pn)
    }
}

/// 通信・ファイル保存用のベジェのストローク
///
/// - Note: `BezierStroke` は、描画の状態（`version`・`gpuEntry`・`rootTransform` など）を持つ
///   書き換えられる class なので、そのまま送ったり保存したりしない。RPC の引数とファイルにはこの値の型を使う。
///   JSON のキーと色の表現（HSBA、`maxRadius` がなければ RGBA）は spatial-painting-rpc の保存形式と同じ。
struct BezierStrokeData: Codable, Sendable {
    /// 色の成分（値の範囲は 0...1）
    enum ColorComponents: Sendable {
        /// Hue, Saturation, Brightness, Alpha
        case hsba(SIMD4<Float>)
        /// Red, Green, Blue, Alpha（maxRadius を持たない古いデータ）
        case rgba(SIMD4<Float>)
    }

    let uuid: UUID
    var points: [SIMD3<Float>]
    var color: ColorComponents
    var maxRadius: Float
    var bezierPoints: [BezierControlPoint]

    init(uuid: UUID, points: [SIMD3<Float>], color: ColorComponents, maxRadius: Float, bezierPoints: [BezierControlPoint]) {
        self.uuid = uuid
        self.points = points
        self.color = color
        self.maxRadius = maxRadius
        self.bezierPoints = bezierPoints
    }

    /// 点とベジェの制御点にアフィン変換を当てたもの
    func applying(_ affine: simd_float4x4) -> BezierStrokeData {
        var data = self
        data.points = points.map { affine.transformPoint($0) }
        data.bezierPoints = bezierPoints.map { $0.applying(affine) }
        return data
    }

    enum CodingKeys: String, CodingKey {
        case uuid
        case points
        case activeColor
        case maxRadius
        case bezierPoints
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let pointArrays = try container.decode([[Float]].self, forKey: .points)
        self.points = pointArrays.map { SIMD3<Float>($0) }

        let colorArray = try container.decode([Float].self, forKey: .activeColor)
        guard colorArray.count == 4 else {
            throw DecodingError.dataCorruptedError(forKey: .activeColor, in: container, debugDescription: "Color array must have 4 elements")
        }
        // maxRadius があれば HSBA、なければ RGBA
        if container.contains(.maxRadius) {
            self.color = .hsba(SIMD4<Float>(colorArray))
        } else {
            self.color = .rgba(SIMD4<Float>(colorArray))
        }

        self.maxRadius = try container.decodeIfPresent(Float.self, forKey: .maxRadius) ?? 1E-2
        self.bezierPoints = try container.decodeIfPresent([BezierControlPoint].self, forKey: .bezierPoints) ?? []
        self.uuid = try container.decodeIfPresent(UUID.self, forKey: .uuid) ?? UUID()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(points.map { [$0.x, $0.y, $0.z] }, forKey: .points)
        // maxRadius を必ず書くので、色は HSBA で書く
        let hsba: SIMD4<Float>
        switch color {
        case .hsba(let value):
            hsba = value
        case .rgba(let value):
            hsba = Self.rgbaToHSBA(value)
        }
        try container.encode([hsba.x, hsba.y, hsba.z, hsba.w], forKey: .activeColor)
        try container.encode(maxRadius, forKey: .maxRadius)
        try container.encode(bezierPoints, forKey: .bezierPoints)
    }

    private static func rgbaToHSBA(_ rgba: SIMD4<Float>) -> SIMD4<Float> {
        let r = rgba.x
        let g = rgba.y
        let b = rgba.z
        let maxValue = max(r, g, b)
        let minValue = min(r, g, b)
        let delta = maxValue - minValue

        var hue: Float = 0
        if delta > 0 {
            if maxValue == r {
                hue = (g - b) / delta
            } else if maxValue == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            hue /= 6
            if hue < 0 { hue += 1 }
        }
        let saturation: Float = maxValue > 0 ? delta / maxValue : 0
        return SIMD4<Float>(hue, saturation, maxValue, rgba.w)
    }
}
