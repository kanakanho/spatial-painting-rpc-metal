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
    /// 起動時に作り、イマーシブ空間を閉じたら止めて捨てる（開き直したら作り直す）
    @ObservationIgnored private(set) var peerManager: PeerManager?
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
        painting = Painting(paintingCanvas: paintingCanvas)
        rpcModel = RPCModel(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            mcPeerIDUUIDWrapper: mcPeerIDUUIDWrapper,
            entities: [
                RPCEntityRegistration<PaintingEntity>(handler: painting),
                RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms),
            ]
        )
        // run(transforming:) で Peer ごとのアフィン行列を自動で当てる（README の書き方）。
        // 共有前に描いても自分の端末での実行が通るよう、座標合わせの画面を開く前の起動時から設定しておく
        rpcModel.affineMatrixProvider = { [weak coordinateTransforms] peerId in
            coordinateTransforms?.affineMatrixs[peerId]
        }
        interaction = InteractionModel(app: self)
        // 相手を早く見つけられるよう、起動時から探索を始める（イマーシブ空間を閉じたら止め、開き直したらまた始める）
        startSync()
    }

    /// 同期を始める（起動時と、イマーシブ空間を開いたとき。動いていれば何もしない）
    func startSync() {
        guard peerManager == nil else { return }
        let manager = PeerManager(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            mcPeerIDUUIDWrapper: mcPeerIDUUIDWrapper,
            serviceType: "paint-metal"
        )
        manager.start()
        peerManager = manager
    }

    /// 同期を終える（イマーシブ空間を閉じたとき）
    func stopSync() {
        guard let manager = peerManager else { return }
        // 切断の通知で探索が再開されないよう、先に通知を止めてから探索を止めて切断する
        // （探索中のまま PeerManager が解放されると落ちるため）
        manager.session.delegate = nil
        manager.stop()
        manager.session.disconnect()
        mcPeerIDUUIDWrapper.standby.removeAll()
        peerManager = nil
    }
}
