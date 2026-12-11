//
//  Math.swift
//  SpatialPaintingMetal
//

import UIKit
import simd

extension SIMD4 where Scalar == Float {
    var xyz3: SIMD3<Float> { SIMD3<Float>(x, y, z) }
}

extension simd_float4x4 {
    static var identity4x4: simd_float4x4 { matrix_identity_float4x4 }

    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4<Float>(t, 1)
    }

    init(translation t: SIMD3<Float>, rotation q: simd_quatf, scale s: SIMD3<Float>) {
        let r = simd_float4x4(q)
        self = simd_float4x4(
            r.columns.0 * s.x,
            r.columns.1 * s.y,
            r.columns.2 * s.z,
            SIMD4<Float>(t, 1)
        )
    }

    init(scale s: SIMD3<Float>) {
        self = simd_float4x4(diagonal: SIMD4<Float>(s, 1))
    }

    var translation3: SIMD3<Float> { columns.3.xyz3 }

    func transformPoint(_ p: SIMD3<Float>) -> SIMD3<Float> {
        (self * SIMD4<Float>(p, 1)).xyz3
    }
}

/// 4x4 のアフィン行列を 3 次元の点に適用する
func matmul4x4x3x1(_ m: simd_float4x4, _ v: SIMD3<Float>) -> SIMD3<Float> {
    m.transformPoint(v)
}

func clampValue(_ v: Float, min minV: Float, max maxV: Float) -> Float {
    Swift.min(Swift.max(v, minV), maxV)
}

/// 点から単位ベクトル方向へ distance 離れた点
func extendedPoint(_ point: SIMD3<Float>, _ vector: SIMD3<Float>, _ distance: Float) -> SIMD3<Float> {
    point + vector * distance
}

/// vector を normalVector を法線とする平面へ射影する
func projectOntoPlane(vector: SIMD3<Float>, normalVector: SIMD3<Float>, epsilon: Float = 1e-8) -> SIMD3<Float> {
    let denom = simd_length_squared(normalVector)
    if denom < epsilon { return vector }
    let t = simd_dot(vector, normalVector) / denom
    return vector - t * normalVector
}

/// 中心 `center` と長辺方向ベクトル `longAxis`、box のサイズ `size` から
/// 回転・スケール・平行移動を含む 4×4 ワールド変換行列を作成する（元アプリと同じ計算）
func makeBoxTransformMatrix(center: SIMD3<Float>, longAxis: SIMD3<Float>, size: SIMD3<Float>) -> simd_float4x4 {
    let axisZ = normalize(longAxis)
    let worldUp = SIMD3<Float>(0, 1, 0)
    var axisX = cross(axisZ, worldUp)
    if length_squared(axisX) < 1e-6 {
        axisX = cross(axisZ, SIMD3<Float>(1, 0, 0))
    }
    axisX = normalize(axisX)
    let axisY = cross(axisX, axisZ)
    let half = size * 0.5
    var m = matrix_identity_float4x4
    m.columns.0 = SIMD4<Float>(axisX * half.x, 0)
    m.columns.1 = SIMD4<Float>(axisY * half.y, 0)
    m.columns.2 = SIMD4<Float>(-axisZ * half.z, 0)
    m.columns.3 = SIMD4<Float>(center, 1)
    return m
}

/// 線分 AB から点 C への垂線ベクトル
func perpendicularVectorFromPointToSegment(a: SIMD3<Float>, b: SIMD3<Float>, c: SIMD3<Float>) -> SIMD3<Float> {
    let ab = b - a
    let ac = c - a
    let t = simd_dot(ac, ab) / simd_dot(ab, ab)
    return c - (a + t * ab)
}

// MARK: - Color

extension UIColor {
    /// レンダリング用のリニア RGBA
    var linearRGBA: SIMD4<Float> {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if !getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 0
            getWhite(&w, alpha: &a)
            r = w
            g = w
            b = w
        }
        func lin(_ c: CGFloat) -> Float {
            let v = Float(c)
            let s = abs(v)
            let l = s <= 0.04045 ? s / 12.92 : powf((s + 0.055) / 1.055, 2.4)
            return v < 0 ? -l : l
        }
        return SIMD4<Float>(lin(r), lin(g), lin(b), Float(a))
    }

    static func srgb(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) -> UIColor {
        UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }

    static let silver = UIColor(red: 220 / 255, green: 220 / 255, blue: 220 / 255, alpha: 1.0)
    static let gold = UIColor(red: 255 / 255, green: 215 / 255, blue: 0 / 255, alpha: 1.0)
}

// MARK: - Geometry tests

/// 向き付き直方体（ワールド変換行列 + ローカルでの半径）
struct OrientedBox {
    /// ローカル → ワールド（スケールを含んでよい）
    var transform: simd_float4x4
    /// ローカル座標での半分のサイズ
    var halfExtents: SIMD3<Float>

    /// 球との交差判定
    func intersects(sphereCenter c: SIMD3<Float>, radius r: Float) -> Bool {
        // 軸ごとにスケールを分離して、ワールドでの OBB にする
        let ax = transform.columns.0.xyz3
        let ay = transform.columns.1.xyz3
        let az = transform.columns.2.xyz3
        let lx = length(ax)
        let ly = length(ay)
        let lz = length(az)
        guard lx > 0, ly > 0, lz > 0 else { return false }
        let ux = ax / lx
        let uy = ay / ly
        let uz = az / lz
        let h = SIMD3<Float>(halfExtents.x * lx, halfExtents.y * ly, halfExtents.z * lz)
        let d = c - transform.translation3
        let local = SIMD3<Float>(dot(d, ux), dot(d, uy), dot(d, uz))
        let closest = simd_clamp(local, -h, h)
        return length_squared(local - closest) <= r * r
    }

    /// レイとの交差（距離を返す）
    func intersect(rayOrigin o: SIMD3<Float>, direction dir: SIMD3<Float>) -> Float? {
        let inv = transform.inverse
        let lo = inv.transformPoint(o)
        let ld = (inv * SIMD4<Float>(dir, 0)).xyz3
        var tmin: Float = -.greatestFiniteMagnitude
        var tmax: Float = .greatestFiniteMagnitude
        for i in 0..<3 {
            if abs(ld[i]) < 1e-8 {
                if lo[i] < -halfExtents[i] || lo[i] > halfExtents[i] { return nil }
            } else {
                var t1 = (-halfExtents[i] - lo[i]) / ld[i]
                var t2 = (halfExtents[i] - lo[i]) / ld[i]
                if t1 > t2 { swap(&t1, &t2) }
                tmin = max(tmin, t1)
                tmax = min(tmax, t2)
                if tmin > tmax { return nil }
            }
        }
        if tmax < 0 { return nil }
        let t = tmin >= 0 ? tmin : tmax
        let hit = (transform * SIMD4<Float>(lo + ld * t, 1)).xyz3
        return distance(hit, o)
    }
}
