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
    let palette: ColorPalette

    init(paintingCanvas: PaintingCanvas, palette: ColorPalette) {
        self.paintingCanvas = paintingCanvas
        self.palette = palette
    }

    struct SetStrokeColorParam: Codable, Sendable {
        let userId: UUID
        let strokeColorName: String
    }

    func setStrokeColor(param: SetStrokeColorParam) -> RPCResult {
        if let color = palette.colorDictionary[param.strokeColorName] {
            paintingCanvas.setActiveColor(userId: param.userId, color: color)
        }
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

    struct ChangeFingerLineWidthParam: Codable, Sendable {
        let userId: UUID
        let toolName: String
    }

    func changeFingerLineWidth(param: ChangeFingerLineWidthParam) -> RPCResult {
        if palette.selectedToolName == param.toolName { return .success(()) }
        palette.selectedToolName = param.toolName
        if let lineWidth = palette.toolBalls.get(withID: param.toolName)?.lineWidth {
            paintingCanvas.setMaxRadius(userId: param.userId, radius: Float(lineWidth))
        }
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

        case setStrokeColor(Painting.SetStrokeColorParam)
        case removeAllStroke
        case removeStroke(Painting.RemoveStrokeParam)
        case finishStroke(Painting.FinishStrokeParam)
        case changeFingerLineWidth(Painting.ChangeFingerLineWidthParam)
        case finishControlPoint(Painting.FinishControlPointParam)

        @MainActor
        func execute(on handler: Painting) -> RPCResult {
            switch self {
            case .setStrokeColor(let p): return handler.setStrokeColor(param: p)
            case .removeAllStroke: return handler.removeAllStroke()
            case .removeStroke(let p): return handler.removeStroke(param: p)
            case .finishStroke(let p): return handler.finishStroke(param: p)
            case .changeFingerLineWidth(let p): return handler.changeFingerLineWidth(param: p)
            case .finishControlPoint(let p): return handler.finishControlPoint(param: p)
            }
        }

        enum CodingKeys: CodingKey {
            case setStrokeColor, removeAllStroke, removeStroke, finishStroke, changeFingerLineWidth, finishControlPoint
        }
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

        /// 高頻度に送るメソッドは再送しない（遅れて届いた点はかえって線を乱すため）
        var allowRetry: Bool {
            switch self {
            case .addStrokePoint, .moveControlPoint: return false
            case .addBezierStrokePoints, .addBezierStrokes: return true
            }
        }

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
