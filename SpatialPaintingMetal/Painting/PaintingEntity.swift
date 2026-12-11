//
//  PaintingEntity.swift
//  SpatialPaintingMetal
//
//  お絵描きの RPC。ImmersiveRPCKit の RPCEntity として定義する。
//  - 全員で同じ結果になる操作は BroadcastMethod（run(syncAll:) でローカル実行 + 全 Peer 送信）
//  - 座標を含む操作は UnicastMethod（Peer ごとにアフィン行列で座標変換して送信）
//

import Foundation
import ImmersiveRPCKit
import UIKit
import simd

/// RPC のハンドラ（受信したメソッドをキャンバスに適用する）
@MainActor
final class Painting {
    let paintingCanvas: PaintingCanvas

    init(paintingCanvas: PaintingCanvas) {
        self.paintingCanvas = paintingCanvas
    }

    /// あるユーザーがこれから描く線の色と太さ
    struct SetUserStrokeStyleParam: Codable, Sendable {
        let userId: UUID
        /// RGBA（0...1）。パレットにない色（描画モードに入ったときの白など）も送れるよう、色そのものを送る
        let color: SIMD4<Float>
        let maxRadius: Float

        init(userId: UUID, color: UIColor, maxRadius: Float) {
            var r: CGFloat = 0
            var g: CGFloat = 0
            var b: CGFloat = 0
            var a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            self.userId = userId
            self.color = SIMD4(Float(r), Float(g), Float(b), Float(a))
            self.maxRadius = maxRadius
        }

        var uiColor: UIColor {
            UIColor(red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: CGFloat(color.w))
        }
    }

    /// そのユーザーの線の色と太さを設定する（受け取った側のパレットの選択には触れない）
    func setUserStrokeStyle(param: SetUserStrokeStyleParam) -> RPCResult {
        paintingCanvas.setActiveColor(userId: param.userId, color: param.uiColor)
        paintingCanvas.setMaxRadius(userId: param.userId, radius: param.maxRadius)
        return .success(())
    }

    func removeAllStroke() -> RPCResult {
        paintingCanvas.reset()
        return .success(())
    }

    struct RemoveStrokeParam: Codable, Sendable {
        let uuid: UUID
    }

    func removeStroke(param: RemoveStrokeParam) -> RPCResult {
        paintingCanvas.removeStroke(strokeId: param.uuid)
        return .success(())
    }

    struct AddStrokePointParam: Codable, Sendable {
        let uuid: UUID
        let point: SIMD3<Float>
        let userId: UUID
    }

    func addStrokePoint(param: AddStrokePointParam) -> RPCResult {
        paintingCanvas.addPoint(param.uuid, param.point, userId: param.userId)
        return .success(())
    }

    struct AddBezierStrokePointsParam: Codable, Sendable {
        let userId: UUID
        let bezierPoints: [BezierPointData]
    }

    func addBezierStrokePoints(param: AddBezierStrokePointsParam) -> RPCResult {
        paintingCanvas.addBezierStrokePoints(userId: param.userId, bezierPoints: param.bezierPoints.map { BezierControlPoint(data: $0) })
        return .success(())
    }

    struct FinishStrokeParam: Codable, Sendable {
        let userId: UUID
    }

    func finishStroke(param: FinishStrokeParam) -> RPCResult {
        paintingCanvas.finishStroke(param.userId)
        return .success(())
    }

    struct AddBezierStrokesParam: Codable, Sendable {
        let strokes: [BezierStrokeData]
    }

    func addBezierStrokes(param: AddBezierStrokesParam) -> RPCResult {
        paintingCanvas.addBezierStrokes(param.strokes.map { BezierStroke(data: $0) })
        return .success(())
    }

    struct MoveControlPointParam: Codable, Sendable {
        let strokeId: UUID
        let controlPointId: UUID
        let controlType: ControlPointType
        let newPosition: SIMD3<Float>
    }

    func moveControlPoint(param: MoveControlPointParam) -> RPCResult {
        paintingCanvas.moveControlPoint(strokeId: param.strokeId, controlPointId: param.controlPointId, controlType: param.controlType, newPosition: param.newPosition)
        return .success(())
    }

    struct FinishControlPointParam: Codable, Sendable {
        let strokeId: UUID
        let controlPointId: UUID
    }

    /// 制御点の移動の終わり。点は moveControlPoint で動かし終えているので、ここでは何もしない
    /// （元の spatial-painting-rpc との通信の形を変えないために残している）
    func finishControlPoint(param: FinishControlPointParam) -> RPCResult {
        .success(())
    }
}

struct PaintingEntity: RPCEntity {
    static let codingKey = "paintingEntity"

    /// 全 Peer で同じ処理をするメソッド
    enum BroadcastMethod: RPCBroadcastMethod {
        typealias Handler = Painting

        case setUserStrokeStyle(Painting.SetUserStrokeStyleParam)
        case removeAllStroke
        case removeStroke(Painting.RemoveStrokeParam)
        case finishStroke(Painting.FinishStrokeParam)
        case finishControlPoint(Painting.FinishControlPointParam)

        @MainActor
        func execute(on handler: Painting) -> RPCResult {
            switch self {
            case .setUserStrokeStyle(let p): return handler.setUserStrokeStyle(param: p)
            case .removeAllStroke: return handler.removeAllStroke()
            case .removeStroke(let p): return handler.removeStroke(param: p)
            case .finishStroke(let p): return handler.finishStroke(param: p)
            case .finishControlPoint(let p): return handler.finishControlPoint(param: p)
            }
        }

        enum CodingKeys: CodingKey {
            case setUserStrokeStyle, removeAllStroke, removeStroke, finishStroke, finishControlPoint
        }

        /// 描画のメソッドはどれも再送しない（遅れて届いた点や操作は、かえって線を乱すため）。
        /// ImmersiveRPCKit の既定は再送ありなので、ここで明示的に切る
        var allowRetry: Bool { false }
    }

    /// 座標を含み、Peer ごとに座標変換して送るメソッド
    enum UnicastMethod: RPCTransformableUnicastMethod {
        typealias Handler = Painting

        case addStrokePoint(Painting.AddStrokePointParam)
        case addBezierStrokePoints(Painting.AddBezierStrokePointsParam)
        case addBezierStrokes(Painting.AddBezierStrokesParam)
        case moveControlPoint(Painting.MoveControlPointParam)

        @MainActor
        func execute(on handler: Painting) -> RPCResult {
            switch self {
            case .addStrokePoint(let p): return handler.addStrokePoint(param: p)
            case .addBezierStrokePoints(let p): return handler.addBezierStrokePoints(param: p)
            case .addBezierStrokes(let p): return handler.addBezierStrokes(param: p)
            case .moveControlPoint(let p): return handler.moveControlPoint(param: p)
            }
        }

        /// 再送しない（BroadcastMethod の allowRetry を参照）
        var allowRetry: Bool { false }

        func applying(affineMatrix m: simd_float4x4) -> Self {
            switch self {
            case .addStrokePoint(let p):
                return .addStrokePoint(.init(uuid: p.uuid, point: matmul4x4x3x1(m, p.point), userId: p.userId))
            case .addBezierStrokePoints(let p):
                return .addBezierStrokePoints(.init(userId: p.userId, bezierPoints: p.bezierPoints.map { $0.applying(m) }))
            case .addBezierStrokes(let p):
                // 送信前に transferData で変換済みのものを渡すので、ここでは変換しない
                return .addBezierStrokes(p)
            case .moveControlPoint(let p):
                return .moveControlPoint(.init(strokeId: p.strokeId, controlPointId: p.controlPointId, controlType: p.controlType, newPosition: matmul4x4x3x1(m, p.newPosition)))
            }
        }

        enum CodingKeys: CodingKey {
            case addStrokePoint, addBezierStrokePoints, addBezierStrokes, moveControlPoint
        }
    }
}

extension RPCModel {
    /// 自端末では実行せず、座標共有済みの Peer へ変換済みのリクエストを送る
    /// （元アプリの `sendRequest(_:mcPeerId:)` で各 Peer に送っていた処理）
    @MainActor
    func sendTransformed(
        affineMatrixs: [Int: simd_float4x4],
        _ makeMethod: (simd_float4x4) -> PaintingEntity.UnicastMethod
    ) {
        let myHash = mcPeerIDUUIDWrapper.mine.hash
        run(transforming: .peers(Array(affineMatrixs.keys))) { peerId in
            guard peerId != myHash, let affine = affineMatrixs[peerId] else { return nil }
            return PaintingEntity.request(makeMethod(affine), to: peerId)
        }
    }
}
