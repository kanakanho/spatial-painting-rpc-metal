//
//  CollisionTypes.swift
//  SpatialPaintingMetal
//
//  RealityKit の CollisionEvents の代わりに、指先の球と各オブジェクトの重なりを毎フレーム調べる。
//

import UIKit
import simd

/// 当たり判定の対象（元アプリでのエンティティ名に対応）
enum ColliderID: Hashable {
    /// 色玉（"red", "r1_1", "m1" など）
    case color(String)
    /// 線の太さ（"size_1" ... "size_5"）
    case tool(String)
    /// 消しゴム
    case eraser
    /// 保存ボタン
    case button
    /// ファイルボタン
    case button2
    /// "draw" / "edit" / "bezier"
    case mode(String)
    /// ストロークそのもの（消しゴム・ストローク選択で使う。元アプリの "clear"）
    case clear(strokeId: UUID)
    /// ベジェの端点・ハンドル
    case control(ControlTarget)
}

enum ColliderShape {
    case sphere(center: SIMD3<Float>, radius: Float)
    case box(OrientedBox)
    /// 折れ線を太さ `radius` で膨らませた形（ストロークの中心線）
    case polyline(PolylineShape)

    func intersects(sphereCenter c: SIMD3<Float>, radius r: Float) -> Bool {
        switch self {
        case .sphere(let center, let radius):
            return distance(center, c) <= radius + r
        case .box(let obb):
            return obb.intersects(sphereCenter: c, radius: r)
        case .polyline(let line):
            return line.intersects(sphereCenter: c, radius: r)
        }
    }
}

/// 点を結んだ折れ線と、その太さ。指先の球が線から `radius + r` 以内にあれば当たり
struct PolylineShape {
    let points: [SIMD3<Float>]
    let radius: Float
    /// 点を囲む箱（遠いストロークを先に外すため）
    let bounds: AxisAlignedBounds

    func intersects(sphereCenter c: SIMD3<Float>, radius r: Float) -> Bool {
        let reach = radius + r
        guard bounds.contains(c, margin: reach), let first = points.first else { return false }
        let reach2 = reach * reach
        var a = first
        if points.count == 1 { return simd_distance_squared(a, c) <= reach2 }
        for b in points.dropFirst() {
            if distanceSquaredFromPointToSegment(c, a, b) <= reach2 { return true }
            a = b
        }
        return false
    }
}

/// 軸に沿った箱
struct AxisAlignedBounds {
    var lower: SIMD3<Float>
    var upper: SIMD3<Float>

    init?(_ points: [SIMD3<Float>]) {
        guard let first = points.first else { return nil }
        lower = first
        upper = first
        for p in points.dropFirst() {
            lower = simd_min(lower, p)
            upper = simd_max(upper, p)
        }
    }

    var center: SIMD3<Float> { (lower + upper) * 0.5 }
    var size: SIMD3<Float> { upper - lower }

    /// 2 つの箱を両方とも囲む箱
    func union(_ other: AxisAlignedBounds) -> AxisAlignedBounds {
        var result = self
        result.lower = simd_min(lower, other.lower)
        result.upper = simd_max(upper, other.upper)
        return result
    }

    func contains(_ p: SIMD3<Float>, margin: Float) -> Bool {
        all(p .>= lower - margin) && all(p .<= upper + margin)
    }
}

/// 点 `p` から線分 `a`–`b` までの距離の二乗
func distanceSquaredFromPointToSegment(_ p: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    let ab = b - a
    let len2 = length_squared(ab)
    guard len2 > 0 else { return simd_distance_squared(p, a) }
    let t = simd_clamp(dot(p - a, ab) / len2, 0, 1)
    return simd_distance_squared(p, a + ab * t)
}

struct Collider {
    let id: ColliderID
    let shape: ColliderShape
}

/// 指先（またはスタイラス先端）の球
enum FingerKind: Hashable {
    case rightHand
    case stylus
}

/// 指先の球の見た目（元アプリで ModelComponent を差し替えていたもの）
struct FingerAppearance {
    var color: UIColor = .white
    var radius: Float = 0.01
    var metallic: Bool = false

    static func plain(_ color: UIColor, radius: Float = 0.01) -> FingerAppearance {
        FingerAppearance(color: color, radius: radius, metallic: false)
    }

    static func metal(_ color: UIColor, radius: Float = 0.01) -> FingerAppearance {
        FingerAppearance(color: color, radius: radius, metallic: true)
    }
}
