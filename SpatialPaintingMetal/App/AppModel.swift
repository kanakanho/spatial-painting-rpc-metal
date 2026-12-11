//
//  AppModel.swift
//  SpatialPaintingMetal
//
//  アプリ全体の状態。通信（ImmersiveRPCKit）、キャンバス、パレット、操作をまとめて持つ。
//

import ImmersiveRPCKit
import SwiftUI

@MainActor
@Observable
final class AppModel {
    let immersiveSpaceID = "ImmersiveSpace"

    enum ImmersiveSpaceState {
        case closed
        case inTransition
        case open
    }

    var immersiveSpaceState = ImmersiveSpaceState.closed

    // MARK: 通信
    let sendExchangeDataWrapper = ExchangeDataWrapper()
    let receiveExchangeDataWrapper = ExchangeDataWrapper()
    let mcPeerIDUUIDWrapper = MCPeerIDUUIDWrapper()
    let coordinateTransforms = CoordinateTransforms()
    let peerManager: PeerManager
    let rpcModel: RPCModel

    // MARK: お絵描き
    let paintingCanvas = PaintingCanvas()
    let palette = ColorPalette()
    let painting: Painting
    let externalStrokeFileWrapper = ExternalStrokeFileWrapper()

    // MARK: 描画・操作
    let snapshotStore = RenderSnapshotStore()
    let environmentLightStore = EnvironmentLightStore()
    @ObservationIgnored private(set) var interaction: InteractionModel!

    /// SwiftUI の openWindow / dismissWindow（イマーシブ空間のボタンから呼ぶため）
    @ObservationIgnored var openWindowAction: ((String) -> Void)?
    @ObservationIgnored var dismissWindowAction: ((String) -> Void)?

    init() {
        painting = Painting(paintingCanvas: paintingCanvas, palette: palette)
        peerManager = PeerManager(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            mcPeerIDUUIDWrapper: mcPeerIDUUIDWrapper,
            serviceType: "paint-metal"
        )
        peerManager.start()
        rpcModel = RPCModel(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            mcPeerIDUUIDWrapper: mcPeerIDUUIDWrapper,
            entities: [
                RPCEntityRegistration<PaintingEntity>(handler: painting),
                RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms),
            ]
        )
        interaction = InteractionModel(app: self)
    }
}
