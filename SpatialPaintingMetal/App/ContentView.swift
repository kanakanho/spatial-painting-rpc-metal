//
//  ContentView.swift
//  SpatialPaintingMetal
//

import ImmersiveRPCKit
import SwiftUI

enum SharedCoordinateState {
    case prepare
    case sharing
    case shared
}

struct ContentView: View {
    @Environment(AppModel.self) private var appModel
    @State private var sharedCoordinateState: SharedCoordinateState = .prepare

    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack {
            Button("File Manager") {
                openWindow(id: "ExternalStroke")
            }
            .padding(.horizontal)

            ToggleImmersiveSpaceButton()

            NavigationStack {
                switch sharedCoordinateState {
                case .prepare:
                    VStack {
                        Spacer()
                        Button("Start Sharing") {
                            sharedCoordinateState = .sharing
                        }
                        // 同期はイマーシブ空間を開いている間だけ動くので、開くまでは押せない
                        .disabled(appModel.immersiveSpaceState != .open)
                        Spacer()
                    }
                case .sharing:
                    TransformationMatrixPreparationView(
                        rpcModel: appModel.rpcModel,
                        coordinateTransforms: appModel.coordinateTransforms
                    )
                case .shared:
                    Text("Shared Coordinate Ready")
                }
            }
            Spacer()
        }
        .padding()
        .frame(minWidth: 500, minHeight: 600)
        .onAppear {
            sharedCoordinateState = .prepare
            appModel.openWindowAction = { id in openWindow(id: id) }
            appModel.dismissWindowAction = { id in dismissWindow(id: id) }
        }
        .onChange(of: appModel.immersiveSpaceState) { _, state in
            // イマーシブ空間を閉じたら同期も終わるので、座標共有は最初からやり直す
            if state == .closed {
                sharedCoordinateState = .prepare
            }
        }
        .onChange(of: appModel.coordinateTransforms.session.state) { _, state in
            if state == .prepared {
                sharedCoordinateState = .shared
            }
        }
    }
}
