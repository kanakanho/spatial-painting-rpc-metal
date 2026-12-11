//
//  MeshFactory.swift
//  SpatialPaintingMetal
//
//  基本図形の生成と、ModelIO による usdz の読み込み（RealityKit は使わない）。
//

import Foundation
import Metal
import ModelIO
import UIKit
import simd

enum MeshFactory {
    /// 半径 1 の球
    static func makeSphere(segments: Int = 24, rings: Int = 16) -> GPUMesh {
        var vertices: [MeshVertex] = []
        var indices: [UInt32] = []
        for r in 0...rings {
            let v = Float(r) / Float(rings)
            let phi = v * .pi
            for s in 0...segments {
                let u = Float(s) / Float(segments)
                let theta = u * 2 * .pi
                let n = SIMD3<Float>(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta))
                vertices.append(MeshVertex(position: SIMD4(n, 1), normal: SIMD4(n, 0)))
            }
        }
        let stride = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for s in 0..<UInt32(segments) {
                let a = r * stride + s
                let b = a + stride
                indices += [a, a + 1, b, a + 1, b + 1, b]
            }
        }
        return GPUMesh(vertices: vertices, indices: indices)!
    }

    /// 一辺 1 の立方体
    static func makeBox() -> GPUMesh {
        var vertices: [MeshVertex] = []
        var indices: [UInt32] = []
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            ([1, 0, 0], [0, 1, 0], [0, 0, 1]), ([-1, 0, 0], [0, 1, 0], [0, 0, -1]),
            ([0, 1, 0], [0, 0, 1], [1, 0, 0]), ([0, -1, 0], [0, 0, -1], [1, 0, 0]),
            ([0, 0, 1], [1, 0, 0], [0, 1, 0]), ([0, 0, -1], [-1, 0, 0], [0, 1, 0]),
        ]
        for (n, u, v) in faces {
            let base = UInt32(vertices.count)
            for (a, b) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                let p = (n + u * a + v * b) * 0.5
                vertices.append(MeshVertex(position: SIMD4(p, 1), normal: SIMD4(n, 0)))
            }
            indices += [base, base + 1, base + 2, base, base + 2, base + 3]
        }
        return GPUMesh(vertices: vertices, indices: indices)!
    }

    /// usdz を読み込み、ルート座標系に揃えた 1 つのモデルにする
    static func loadModel(named name: String, fallbackColor: UIColor = .lightGray) -> GPUModel? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "usdz") else {
            print("model not found: \(name)")
            return nil
        }
        let asset = MDLAsset(url: url)
        var meshes: [GPUMesh] = []

        func visit(_ object: MDLObject) {
            if let mesh = object as? MDLMesh {
                meshes += convert(mesh: mesh, object: object, fallbackColor: fallbackColor)
            }
            for child in object.children.objects {
                visit(child)
            }
        }
        for i in 0..<asset.count {
            visit(asset.object(at: i))
        }
        return meshes.isEmpty ? nil : GPUModel(meshes: meshes)
    }

    private static func convert(mesh: MDLMesh, object: MDLObject, fallbackColor: UIColor) -> [GPUMesh] {
        if mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3) == nil {
            mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
        }
        guard let posData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3),
            let nrmData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
        else { return [] }

        let world = MDLTransform.globalTransform(with: object, atTime: 0)
        let normalMatrix = world.inverse.transpose

        var vertices: [MeshVertex] = []
        vertices.reserveCapacity(mesh.vertexCount)
        for i in 0..<mesh.vertexCount {
            let p = posData.dataStart.advanced(by: i * posData.stride).assumingMemoryBound(to: Float.self)
            let n = nrmData.dataStart.advanced(by: i * nrmData.stride).assumingMemoryBound(to: Float.self)
            let wp = world * SIMD4<Float>(p[0], p[1], p[2], 1)
            var wn = (normalMatrix * SIMD4<Float>(n[0], n[1], n[2], 0)).xyz3
            if length(wn) > 0 { wn = normalize(wn) }
            vertices.append(MeshVertex(position: SIMD4(wp.xyz3, 1), normal: SIMD4(wn, 0)))
        }

        var result: [GPUMesh] = []
        for case let submesh as MDLSubmesh in mesh.submeshes ?? [] {
            guard submesh.geometryType == .triangles else { continue }
            let indexBuffer = submesh.indexBuffer(asIndexType: .uint32)
            let map = indexBuffer.map()
            let ptr = map.bytes.assumingMemoryBound(to: UInt32.self)
            let indices = Array(UnsafeBufferPointer(start: ptr, count: submesh.indexCount))
            let color = baseColor(of: submesh.material) ?? fallbackColor.linearRGBA
            if let gpu = GPUMesh(vertices: vertices, indices: indices, baseColor: color) {
                result.append(gpu)
            }
        }
        return result
    }

    /// UsdPreviewSurface の diffuseColor / opacity（ModelIO では baseColor / opacity）
    private static func baseColor(of material: MDLMaterial?) -> SIMD4<Float>? {
        guard let material, let base = material.property(with: .baseColor) else { return nil }
        var rgb: SIMD3<Float>
        switch base.type {
        case .float3: rgb = base.float3Value
        case .float4: rgb = base.float4Value.xyz3
        case .color:
            if let c = base.color, let comps = c.components, comps.count >= 3 {
                rgb = SIMD3(Float(comps[0]), Float(comps[1]), Float(comps[2]))
            } else {
                return nil
            }
        default: return nil
        }
        var alpha: Float = 1
        if let o = material.property(with: .opacity), o.type == .float {
            alpha = o.floatValue
        }
        return SIMD4(rgb, alpha)
    }
}

/// アプリで使うモデル・図形
@MainActor
final class ModelLibrary {
    static let shared = ModelLibrary()

    let sphere = MeshFactory.makeSphere()
    let box = MeshFactory.makeBox()

    let board: GPUModel?
    let button: GPUModel?
    let button2: GPUModel?
    let save: GPUModel?
    let importLoupe: GPUModel?
    let importFilm: GPUModel?
    let draw: GPUModel?
    let edit: GPUModel?
    let bezier: GPUModel?

    private init() {
        board = MeshFactory.loadModel(named: "board")
        button = MeshFactory.loadModel(named: "button")
        button2 = MeshFactory.loadModel(named: "button2")
        save = MeshFactory.loadModel(named: "save")
        importLoupe = MeshFactory.loadModel(named: "import_loupe")
        importFilm = MeshFactory.loadModel(named: "import_film")
        draw = MeshFactory.loadModel(named: "draw_5", fallbackColor: .white)
        edit = MeshFactory.loadModel(named: "edit_5", fallbackColor: .white)
        bezier = MeshFactory.loadModel(named: "bezier_1", fallbackColor: .white)
    }
}
