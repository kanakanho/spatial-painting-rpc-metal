//
//  SpatialPaintingMetalApp.swift
//  SpatialPaintingMetal
//
//  RealityKit を使わず、CompositorServices + Metal で描画するイマーシブ空間。
//

import CompositorServices
import SwiftUI

@main
struct SpatialPaintingMetalApp: App {
    @State private var appModel = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appModel)
        }
        .windowResizability(.contentSize)

        WindowGroup(id: "ExternalStroke") {
            ExternalStrokeView()
                .environment(appModel)
        }

        ImmersiveSpace(id: appModel.immersiveSpaceID) {
            CompositorLayer(configuration: LayerConfiguration()) { layerRenderer in
                startRendering(layerRenderer)
            }
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
        .upperLimbVisibility(.visible)
    }

    @MainActor
    private func startRendering(_ layerRenderer: LayerRenderer) {
        let appModel = appModel
        let interaction = appModel.interaction!
        interaction.start()
        appModel.startSync()

        layerRenderer.onSpatialEvent = { events in
            interaction.handleSpatialEvents(events)
        }

        let renderer = Renderer(
            layerRenderer: layerRenderer,
            worldTracking: interaction.worldTracking,
            snapshotStore: appModel.snapshotStore,
            environmentLightStore: appModel.environmentLightStore,
            sphere: ModelLibrary.shared.sphere,
            box: ModelLibrary.shared.box
        ) { state in
            Task { @MainActor in
                switch state {
                case .running:
                    if appModel.immersiveSpaceState != .open {
                        appModel.immersiveSpaceState = .open
                    }
                case .invalidated:
                    interaction.stop()
                    appModel.stopSync()
                    appModel.immersiveSpaceState = .closed
                default:
                    break
                }
            }
        }
        renderer.start()
    }
}

/// 両目を 1 枚のテクスチャ配列に描く（layered）。使えなければ shared。
struct LayerConfiguration: CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities, configuration: inout LayerRenderer.Configuration) {
        configuration.depthFormat = .depth32Float
        configuration.colorFormat = .bgra8Unorm_srgb
        let foveation = capabilities.supportsFoveation
        configuration.isFoveationEnabled = foveation
        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions = foveation ? [.foveationEnabled] : []
        let layouts = capabilities.supportedLayouts(options: options)
        configuration.layout = layouts.contains(.layered) ? .layered : .shared
    }
}
