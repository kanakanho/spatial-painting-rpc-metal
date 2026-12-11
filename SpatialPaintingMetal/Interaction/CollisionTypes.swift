//
//  CollisionTypes.swift
//  SpatialPaintingMetal
//
//  RealityKit の CollisionEvents の代わりに、指先の球と各オブジェクトの重なりを毎フレーム調べる。
//

import simd
import UIKit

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
    /// ストロークを消すための当たり判定（"clear"）
    case clear(strokeId: UUID, index: Int)
    /// ベジェの端点・ハンドル
    case control(ControlTarget)
}

enum ColliderShape {
    case sphere(center: SIMD3<Float>, radius: Float)
    case box(OrientedBox)

    func intersects(sphereCenter c: SIMD3<Float>, radius r: Float) -> Bool {
        switch self {
        case .sphere(let center, let radius):
            return distance(center, c) <= radius + r
        case .box(let obb):
            return obb.intersects(sphereCenter: c, radius: r)
        }
    }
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
