//
//  Renderer.swift
//  SpatialPaintingMetal
//
//  CompositorServices の描画ループ（Xcode の Metal テンプレートを基にしている）。
//  シーンは MainActor 側で組み立てた RenderSnapshot を毎フレーム受け取って描く。
//

import ARKit
import CompositorServices
import Metal
import simd

private let maxBuffersInFlight = 3

extension LayerRenderer.Clock.Instant {
    var timeInterval: TimeInterval {
        let components = LayerRenderer.Clock.Instant.epoch.duration(to: self).components
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

final class Renderer: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let layerRenderer: LayerRenderer
    let worldTracking: WorldTrackingProvider
    let snapshotStore: RenderSnapshotStore
    let environmentLightStore: EnvironmentLightStore
    let onStateChange: @Sendable (LayerRenderer.State) -> Void

    private let meshOpaque: MTLRenderPipelineState
    private let meshTranslucent: MTLRenderPipelineState
    private let strokeOpaque: MTLRenderPipelineState
    private let strokeTranslucent: MTLRenderPipelineState
    private let meshDepthOnly: MTLRenderPipelineState
    private let strokeDepthOnly: MTLRenderPipelineState
    /// ベジェ 1 区間の頂点数（triangle strip で、曲線上の 1 点につき帯の両側の 2 頂点）
    private static let bezierVerticesPerSegment = BezierStroke.curveResolution * 2
    /// ベジェのストローク（GPU で曲線を復元する）
    private let bezierOpaque: MTLRenderPipelineState
    private let bezierTranslucent: MTLRenderPipelineState
    private let bezierDepthOnly: MTLRenderPipelineState
    /// 球・箱をまとめて描くインスタンス描画用
    private let meshInstancedOpaque: MTLRenderPipelineState
    private let meshInstancedTranslucent: MTLRenderPipelineState
    private let meshInstancedDepthOnly: MTLRenderPipelineState
    /// ベジェ編集の制御点
    private let controlOpaque: MTLRenderPipelineState
    private let controlTranslucent: MTLRenderPipelineState
    private let controlDepthOnly: MTLRenderPipelineState
    /// ハンドルの球（インポスター）
    private let controlSphere: MTLRenderPipelineState
    /// インスタンスごとの行列と色（フレームごとに使い回す）
    private var instanceBuffers: [MTLBuffer?] = Array(repeating: nil, count: maxBuffersInFlight)
    private var instanceSlot = 0
    private var instanceOffset = 0
    private let depthWrite: MTLDepthStencilState
    /// 深度プリパスで書いた面（＝その物体のいちばん手前の面）だけに色を塗る
    private let depthNearestOnly: MTLDepthStencilState

    private let sphere: GPUMesh
    private let box: GPUMesh

    /// 部屋の光（球面調和関数 L2 の 9 係数 + [9] x: 有効, y: 露出）
    private let environmentSHBuffer: MTLBuffer
    private let environmentSHPipeline: MTLComputePipelineState
    private let environmentSampler: MTLSamplerState
    private var environmentVersion = -1

    private let endFrameEvent: MTLSharedEvent
    private var committedFrameIndex: UInt64 = 0

    init(layerRenderer: LayerRenderer,
         worldTracking: WorldTrackingProvider,
         snapshotStore: RenderSnapshotStore,
         environmentLightStore: EnvironmentLightStore,
         sphere: GPUMesh,
         box: GPUMesh,
         onStateChange: @escaping @Sendable (LayerRenderer.State) -> Void) {
        self.layerRenderer = layerRenderer
        self.device = layerRenderer.device
        self.commandQueue = device.makeCommandQueue()!
        self.worldTracking = worldTracking
        self.snapshotStore = snapshotStore
        self.environmentLightStore = environmentLightStore
        self.sphere = sphere
        self.box = box
        self.onStateChange = onStateChange

        endFrameEvent = device.makeSharedEvent()!
        endFrameEvent.signaledValue = UInt64(maxBuffersInFlight)
        committedFrameIndex = UInt64(maxBuffersInFlight)

        let device = layerRenderer.device
        let colorFormat = layerRenderer.configuration.colorFormat
        let depthFormat = layerRenderer.configuration.depthFormat
        let viewCount = layerRenderer.properties.viewCount
        let library = device.makeDefaultLibrary()!
        environmentSHPipeline = try! device.makeComputePipelineState(function: library.makeFunction(name: "projectEnvironmentSH")!)
        environmentSHBuffer = device.makeBuffer(length: MemoryLayout<SIMD4<Float>>.stride * 10, options: .storageModeShared)!
        memset(environmentSHBuffer.contents(), 0, environmentSHBuffer.length)
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.mipFilter = .linear
        environmentSampler = device.makeSamplerState(descriptor: sd)!
        func pipeline(vertex: String, fragment: String = "litFragment", blended: Bool, depthOnly: Bool = false) -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = colorFormat
            d.depthAttachmentPixelFormat = depthFormat
            d.maxVertexAmplificationCount = viewCount
            if depthOnly {
                d.colorAttachments[0].writeMask = []
            }
            if blended {
                let c = d.colorAttachments[0]!
                c.isBlendingEnabled = true
                c.rgbBlendOperation = .add
                c.alphaBlendOperation = .add
                c.sourceRGBBlendFactor = .one
                c.sourceAlphaBlendFactor = .one
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try! device.makeRenderPipelineState(descriptor: d)
        }
        meshOpaque = pipeline(vertex: "meshVertex", blended: false)
        meshTranslucent = pipeline(vertex: "meshVertex", blended: true)
        strokeOpaque = pipeline(vertex: "strokeVertex", blended: false)
        strokeTranslucent = pipeline(vertex: "strokeVertex", blended: true)
        meshDepthOnly = pipeline(vertex: "meshVertex", blended: false, depthOnly: true)
        strokeDepthOnly = pipeline(vertex: "strokeVertex", blended: false, depthOnly: true)
        bezierOpaque = pipeline(vertex: "bezierStrokeVertex", blended: false)
        bezierTranslucent = pipeline(vertex: "bezierStrokeVertex", blended: true)
        bezierDepthOnly = pipeline(vertex: "bezierStrokeVertex", blended: false, depthOnly: true)
        meshInstancedOpaque = pipeline(vertex: "meshInstancedVertex", blended: false)
        meshInstancedTranslucent = pipeline(vertex: "meshInstancedVertex", blended: true)
        meshInstancedDepthOnly = pipeline(vertex: "meshInstancedVertex", blended: false, depthOnly: true)
        controlOpaque = pipeline(vertex: "controlVertex", blended: false)
        controlTranslucent = pipeline(vertex: "controlVertex", blended: true)
        controlDepthOnly = pipeline(vertex: "controlVertex", blended: false, depthOnly: true)
        controlSphere = pipeline(vertex: "controlSphereVertex", fragment: "sphereImpostorFragment", blended: false)

        let dw = MTLDepthStencilDescriptor()
        dw.depthCompareFunction = .greater  // reverse-Z
        dw.isDepthWriteEnabled = true
        depthWrite = device.makeDepthStencilState(descriptor: dw)!
        let dn = MTLDepthStencilDescriptor()
        dn.depthCompareFunction = .greaterEqual
        dn.isDepthWriteEnabled = false
        depthNearestOnly = device.makeDepthStencilState(descriptor: dn)!
    }

    /// 描画スレッドを起動する
    func start() {
        let thread = Thread { [self] in
            renderLoop()
        }
        thread.name = "RenderThread"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func renderLoop() {
        while true {
            switch layerRenderer.state {
            case .invalidated:
                onStateChange(.invalidated)
                return
            case .paused:
                onStateChange(.paused)
                layerRenderer.waitUntilRunning()
            default:
                onStateChange(.running)
                autoreleasepool { renderFrame() }
            }
        }
    }

    private func renderFrame() {
        guard let frame = layerRenderer.queryNextFrame() else { return }
        guard endFrameEvent.wait(untilSignaledValue: committedFrameIndex - UInt64(maxBuffersInFlight), timeoutMS: 10000) else { return }

        frame.startUpdate()
        let snapshot = snapshotStore.current()
        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        updateEnvironmentLighting(commandBuffer)
        let drawables = frame.queryDrawables()
        guard !drawables.isEmpty else { return }

        frame.startSubmission()
        instanceSlot = Int(committedFrameIndex % UInt64(maxBuffersInFlight))
        instanceOffset = 0
        for drawable in drawables {
            render(drawable: drawable, snapshot: snapshot, commandBuffer: commandBuffer)
        }
        committedFrameIndex += 1
        commandBuffer.encodeSignalEvent(endFrameEvent, value: committedFrameIndex)
        commandBuffer.commit()
        frame.endSubmission()
    }

    private func render(drawable: LayerRenderer.Drawable, snapshot: RenderSnapshot, commandBuffer: MTLCommandBuffer) {
        let time = drawable.frameTiming.presentationTime.timeInterval
        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: time)
        drawable.deviceAnchor = deviceAnchor

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.colorTextures[0]
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.depthAttachment.texture = drawable.depthTextures[0]
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .store
        pass.depthAttachment.clearDepth = 0.0
        pass.rasterizationRateMap = drawable.rasterizationRateMaps.first
        if layerRenderer.configuration.layout == .layered {
            pass.renderTargetArrayLength = drawable.views.count
        }

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        // 視点
        let originFromDevice = deviceAnchor?.originFromAnchorTransform ?? matrix_identity_float4x4
        var viewUniforms = ViewUniforms(
            viewProjection: (matrix_identity_float4x4, matrix_identity_float4x4),
            cameraPosition: (.zero, .zero)
        )
        func eye(_ i: Int) -> (simd_float4x4, SIMD4<Float>) {
            let view = drawable.views[i]
            let cameraFromOrigin = originFromDevice * view.transform
            let projection = drawable.computeProjection(viewIndex: i)
            return (projection * cameraFromOrigin.inverse, cameraFromOrigin.columns.3)
        }
        let e0 = eye(0)
        let e1 = drawable.views.count > 1 ? eye(1) : e0
        viewUniforms.viewProjection = (e0.0, e1.0)
        viewUniforms.cameraPosition = (e0.1, e1.1)

        let viewports = drawable.views.map { $0.textureMap.viewport }
        encoder.setViewports(viewports)
        if drawable.views.count > 1 {
            let layered = layerRenderer.configuration.layout == .layered
            var mappings = (0..<drawable.views.count).map {
                MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0), renderTargetArrayIndexOffset: layered ? UInt32($0) : 0)
            }
            encoder.setVertexAmplificationCount(viewports.count, viewMappings: &mappings)
        }
        encoder.setFrontFacing(.counterClockwise)
        encoder.setVertexBytes(&viewUniforms, length: MemoryLayout<ViewUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&viewUniforms, length: MemoryLayout<ViewUniforms>.stride, index: 1)
        encoder.setFragmentBuffer(environmentSHBuffer, offset: 0, index: 3)

        let opaqueItems = snapshot.items.filter { !$0.isTranslucent }
        let translucentItems = snapshot.items.filter { $0.isTranslucent }
        let translucentStrokes = snapshot.strokes.filter { $0.isTranslucent }

        // ストロークの表（ストロークの番号で引く）と、共有バッファ
        let shared = snapshot.shared
        if let shared {
            var table = [StrokeInfo](repeating: StrokeInfo(), count: max(shared.slotCount, 1))
            for s in snapshot.strokes {
                var info = StrokeInfo()
                info.model = s.transform
                info.color = s.color
                info.points = SIMD4(UInt32(s.pointRange.lowerBound), UInt32(s.pointRange.count), s.isTranslucent ? 0 : 1, 0)
                info.segments = SIMD4(UInt32(s.segmentRange.lowerBound), UInt32(s.segmentRange.count), s.maxRadius.bitPattern, 0)
                for (k, r) in s.controlRanges.enumerated() where k < 4 {
                    info.controlStart[k] = UInt32(r.lowerBound)
                    info.controlCount[k] = UInt32(r.count)
                }
                table[s.slot] = info
            }
            if let (buffer, offset) = upload(table) {
                encoder.setVertexBuffer(buffer, offset: offset, index: 5)
            }
            encoder.setVertexBytes(shared.controlPalette, length: MemoryLayout<SIMD4<Float>>.stride * max(shared.controlPalette.count, 1), index: 7)
        }
        func setPass(mode: UInt32, category: UInt32 = 0) {
            var params = PassParams(mode: mode, slotCount: UInt32(shared?.slotCount ?? 0), category: category)
            encoder.setVertexBytes(&params, length: MemoryLayout<PassParams>.stride, index: 6)
        }

        // 不透明（球・箱はまとめて描く）
        encoder.setDepthStencilState(depthWrite)
        encoder.setCullMode(.back)
        encoder.setRenderPipelineState(meshOpaque)
        for item in opaqueItems where !item.isInstanceable { draw(item, encoder) }
        let opaqueBatch = prepareBatch(opaqueItems.filter(\.isInstanceable))
        encoder.setRenderPipelineState(meshInstancedOpaque)
        encodeBatch(opaqueBatch, encoder)
        if let shared {
            // 不透明なストロークは全部まとめて 1 回で描く
            // （点で描くものと、ベジェから GPU で曲線を復元するものの 2 回）
            let opaqueStrokes = snapshot.strokes.filter { !$0.isTranslucent }
            if opaqueStrokes.contains(where: { $0.pointRange.count >= 2 }) {
                encoder.setCullMode(.none)
                encoder.setRenderPipelineState(strokeOpaque)
                encoder.setVertexBuffer(shared.points, offset: 0, index: 0)
                setPass(mode: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: shared.pointCount * 6)
            }
            if shared.segmentCount > 0, opaqueStrokes.contains(where: { !$0.segmentRange.isEmpty }) {
                encoder.setCullMode(.none)
                encoder.setRenderPipelineState(bezierOpaque)
                encoder.setVertexBuffer(shared.segments, offset: 0, index: 8)
                setPass(mode: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: Self.bezierVerticesPerSegment,
                                       instanceCount: shared.segmentCount)
            }
            // 制御点（不透明の箱・球）も種類ごとに 1 回
            if snapshot.drawControls {
                encoder.setCullMode(.back)
                encoder.setRenderPipelineState(controlOpaque)
                drawControls(.opaqueBox, mesh: box, shared, encoder, setPass)
                // ハンドルの球は 1 個 2 枚の三角形（インポスター）で描く
                let sphereCount = shared.controlCounts[ControlCategory.opaqueSphere.rawValue]
                if sphereCount > 0 {
                    encoder.setCullMode(.none)
                    encoder.setRenderPipelineState(controlSphere)
                    setPass(mode: 1, category: UInt32(ControlCategory.opaqueSphere.rawValue))
                    encoder.setVertexBuffer(shared.controls[ControlCategory.opaqueSphere.rawValue], offset: 0, index: 4)
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: sphereCount)
                }
            }
        }

        // 半透明: ストロークも球・箱もまとめて奥から手前へ並べ、物体ごとに
        //   1. 深度だけ書く（その物体のいちばん手前の面が残る）
        //   2. その面にだけ色を重ねる
        // 同じ物体の裏側や自分自身との重なりが二重に混ざらないようにするため。
        // また、色を出すピクセルには必ず深度も残す。visionOS の合成（パススルー・手・ウィンドウとの
        // 重ね合わせ、頭の動きの補正）は深度を使うので、深度が空のまま色だけあると
        // 実機でブロック状の乱れが出る。
        enum Translucent {
            case item(DrawItem)
            case stroke(StrokeDrawItem)
        }
        let cam = e0.1.xyz3
        // 半透明の球・箱が多いときは 1 個ずつ並べ替えて描くと重すぎるので、ストロークの後にまとめて描く
        let translucentShapes = translucentItems.filter { !$0.drawLast && $0.isInstanceable }
        let batchTranslucentShapes = translucentShapes.count > Self.translucentBatchThreshold
        var translucents: [(Float, Translucent)] = translucentItems.filter {
            !$0.drawLast && !(batchTranslucentShapes && $0.isInstanceable)
        }.map {
            (distance($0.transform.translation3, cam), .item($0))
        }
        if shared != nil {
            translucents += translucentStrokes.map {
                (distance($0.transform.transformPoint($0.center), cam), .stroke($0))
            }
        }
        translucents.sort { $0.0 > $1.0 }
        for (_, t) in translucents {
            switch t {
            case .item(let item):
                encoder.setCullMode(.back)
                encoder.setDepthStencilState(depthWrite)
                encoder.setRenderPipelineState(meshDepthOnly)
                draw(item, encoder)
                encoder.setDepthStencilState(depthNearestOnly)
                encoder.setRenderPipelineState(meshTranslucent)
                draw(item, encoder)
            case .stroke(let stroke):
                // 球・箱の描画で 0 番が書き換わっているので、毎回つなぎ直す
                // （つなぎ直さないと、球・箱の後に並んだストロークが消える）
                guard let shared else { continue }
                setPass(mode: 1)
                encoder.setCullMode(.none)
                if !stroke.segmentRange.isEmpty {
                    // ベジェの区間ごとに 1 インスタンス（曲線は GPU で復元する）
                    encoder.setVertexBuffer(shared.segments, offset: 0, index: 8)
                    for (pipelineState, depth) in [(bezierDepthOnly, depthWrite), (bezierTranslucent, depthNearestOnly)] {
                        encoder.setDepthStencilState(depth)
                        encoder.setRenderPipelineState(pipelineState)
                        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: Self.bezierVerticesPerSegment,
                                               instanceCount: stroke.segmentRange.count, baseInstance: stroke.segmentRange.lowerBound)
                    }
                } else {
                    encoder.setVertexBuffer(shared.points, offset: 0, index: 0)
                    // ストロークの点は共有バッファの一部分。点 p と p+1 の四角形ごとに 6 頂点
                    let start = stroke.pointRange.lowerBound * 6
                    let count = (stroke.pointRange.count - 1) * 6
                    encoder.setDepthStencilState(depthWrite)
                    encoder.setRenderPipelineState(strokeDepthOnly)
                    encoder.drawPrimitives(type: .triangle, vertexStart: start, vertexCount: count)
                    encoder.setDepthStencilState(depthNearestOnly)
                    encoder.setRenderPipelineState(strokeTranslucent)
                    encoder.drawPrimitives(type: .triangle, vertexStart: start, vertexCount: count)
                }
            }
        }
        encoder.setCullMode(.back)
        if batchTranslucentShapes {
            let batch = prepareBatch(translucentShapes)
            encoder.setDepthStencilState(depthWrite)
            encoder.setRenderPipelineState(meshInstancedDepthOnly)
            encodeBatch(batch, encoder)
            encoder.setDepthStencilState(depthNearestOnly)
            encoder.setRenderPipelineState(meshInstancedTranslucent)
            encodeBatch(batch, encoder)
        }
        // 半透明の制御点（未選択の端点の箱など）は並べ替えずにまとめて描く
        if let shared, snapshot.drawControls {
            encoder.setDepthStencilState(depthWrite)
            encoder.setRenderPipelineState(controlDepthOnly)
            drawControls(.translucentBox, mesh: box, shared, encoder, setPass)
            encoder.setDepthStencilState(depthNearestOnly)
            encoder.setRenderPipelineState(controlTranslucent)
            drawControls(.translucentBox, mesh: box, shared, encoder, setPass)
        }
        // 中身を包む箱は最後に重ねる（先に深度を書くと中のストロークが隠れるため）
        for item in translucentItems where item.drawLast {
            encoder.setDepthStencilState(depthWrite)
            encoder.setRenderPipelineState(meshDepthOnly)
            draw(item, encoder)
            encoder.setDepthStencilState(depthNearestOnly)
            encoder.setRenderPipelineState(meshTranslucent)
            draw(item, encoder)
        }

        encoder.endEncoding()
        drawable.encodePresent(commandBuffer: commandBuffer)
    }

    /// 環境プローブが変わったら、キューブマップから拡散光（球面調和関数）を GPU で計算し直す
    private func updateEnvironmentLighting(_ commandBuffer: MTLCommandBuffer) {
        guard let probe = environmentLightStore.current() else {
            if environmentVersion != -1 {
                // プローブがなくなったら固定のライトに戻す（GPU 上で順番どおりに書き換える）
                if let blit = commandBuffer.makeBlitCommandEncoder() {
                    let stride = MemoryLayout<SIMD4<Float>>.stride
                    blit.fill(buffer: environmentSHBuffer, range: (stride * 9)..<(stride * 10), value: 0)
                    blit.endEncoding()
                }
                environmentVersion = -1
            }
            return
        }
        guard probe.version != environmentVersion,
              probe.texture.textureType == .typeCube,
              let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        environmentVersion = probe.version
        var params = EnvironmentSHParams(originFromProbe: probe.originFromProbe, exposure: Self.environmentExposure)
        encoder.setComputePipelineState(environmentSHPipeline)
        encoder.setTexture(probe.texture, index: 0)
        encoder.setSamplerState(environmentSampler, index: 0)
        encoder.setBytes(&params, length: MemoryLayout<EnvironmentSHParams>.stride, index: 0)
        encoder.setBuffer(environmentSHBuffer, offset: 0, index: 1)
        encoder.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        encoder.endEncoding()
    }

    /// 環境マップの明るさに掛ける倍率（実機で見え方を合わせるための調整値）
    static let environmentExposure: Float = 1.0

    /// 半透明の球・箱がこの数を超えたら、並べ替えずにまとめて描く
    static let translucentBatchThreshold = 32

    private struct Batch {
        let mesh: GPUMesh
        let buffer: MTLBuffer
        let offset: Int
        let count: Int
    }

    /// 毎フレーム変わる小さなデータを、フレームごとのバッファに書き込む
    private func upload<T>(_ array: [T]) -> (MTLBuffer, Int)? {
        guard !array.isEmpty else { return nil }
        let size = array.count * MemoryLayout<T>.stride
        let aligned = (instanceOffset + 255) & ~255
        if instanceBuffers[instanceSlot] == nil || aligned + size > instanceBuffers[instanceSlot]!.length {
            // 足りなければ作り直す（それまでの描画命令は古いバッファを保持しているので安全）
            let length = max(size * 2, (instanceBuffers[instanceSlot]?.length ?? 0) * 2, 64 * 1024)
            instanceBuffers[instanceSlot] = device.makeBuffer(length: length, options: .storageModeShared)
            instanceOffset = 0
        } else {
            instanceOffset = aligned
        }
        guard let buffer = instanceBuffers[instanceSlot] else { return nil }
        array.withUnsafeBytes { raw in
            (buffer.contents() + instanceOffset).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
        }
        let offset = instanceOffset
        instanceOffset += size
        return (buffer, offset)
    }

    /// 球・箱を形ごとにまとめ、行列と色をインスタンス用のバッファに書き込む
    private func prepareBatch(_ items: [DrawItem]) -> [Batch] {
        var spheres: [InstanceData] = []
        var boxes: [InstanceData] = []
        for item in items {
            let d = InstanceData(model: item.transform, color: item.color,
                                 params: SIMD4(item.metallic ? 1 : 0, item.unlit ? 1 : 0, 0, 0))
            switch item.shape {
            case .sphere: spheres.append(d)
            case .box: boxes.append(d)
            case .mesh: break
            }
        }
        var result: [Batch] = []
        for (mesh, list) in [(sphere, spheres), (box, boxes)] {
            guard let (buffer, offset) = upload(list) else { continue }
            result.append(Batch(mesh: mesh, buffer: buffer, offset: offset, count: list.count))
        }
        return result
    }

    /// 制御点を種類ごとに 1 回で描く（手放した領域などはシェーダーが捨てる）
    private func drawControls(_ category: ControlCategory, mesh: GPUMesh, _ shared: SharedBuffers,
                              _ encoder: MTLRenderCommandEncoder, _ setPass: (UInt32, UInt32) -> Void) {
        let count = shared.controlCounts[category.rawValue]
        guard count > 0 else { return }
        setPass(1, UInt32(category.rawValue))
        encoder.setVertexBuffer(mesh.vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBuffer(shared.controls[category.rawValue], offset: 0, index: 4)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: mesh.indexType,
                                      indexBuffer: mesh.indexBuffer, indexBufferOffset: 0, instanceCount: count)
    }

    private func encodeBatch(_ batch: [Batch], _ encoder: MTLRenderCommandEncoder) {
        for b in batch {
            encoder.setVertexBuffer(b.mesh.vertexBuffer, offset: 0, index: 0)
            encoder.setVertexBuffer(b.buffer, offset: b.offset, index: 4)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: b.mesh.indexCount, indexType: b.mesh.indexType,
                                          indexBuffer: b.mesh.indexBuffer, indexBufferOffset: 0, instanceCount: b.count)
        }
    }

    private func draw(_ item: DrawItem, _ encoder: MTLRenderCommandEncoder) {
        let meshes: [(GPUMesh, SIMD4<Float>)]
        switch item.shape {
        case .sphere: meshes = [(sphere, item.color)]
        case .box: meshes = [(box, item.color)]
        case .mesh(let m): meshes = [(m, item.color)]
        }
        for (mesh, color) in meshes {
            var uniforms = DrawUniforms(
                model: item.transform,
                normalMatrix: item.transform.inverse.transpose,
                color: color,
                params: SIMD4(item.metallic ? 1 : 0, item.unlit ? 1 : 0, 0, 0)
            )
            encoder.setVertexBuffer(mesh.vertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DrawUniforms>.stride, index: 2)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: mesh.indexType, indexBuffer: mesh.indexBuffer, indexBufferOffset: 0)
        }
    }

}

/// Shaders.metal の EnvironmentSHParams と同じレイアウト
struct EnvironmentSHParams {
    var originFromProbe: simd_float4x4
    var exposure: Float
    var padding: SIMD3<Float> = .zero

    init(originFromProbe: simd_float4x4, exposure: Float) {
        self.originFromProbe = originFromProbe
        self.exposure = exposure
    }
}
