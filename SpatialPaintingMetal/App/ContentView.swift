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
        .onChange(of: appModel.coordinateTransforms.session.state) { _, state in
            if state == .prepared {
                sharedCoordinateState = .shared
            }
        }
    }
}
