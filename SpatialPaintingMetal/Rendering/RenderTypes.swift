//
//  RenderTypes.swift
//  SpatialPaintingMetal
//
//  MainActor 側で組み立てたシーンを、描画スレッドへ渡すための値。
//

import Foundation
import Metal
import simd

enum GPU {
    static let device: MTLDevice = MTLCreateSystemDefaultDevice()!
}

/// シェーダと同じレイアウト（Shaders.metal を参照）
struct MeshVertex {
    var position: SIMD4<Float>
    var normal: SIMD4<Float>
}

struct StrokeVertex {
    /// xyz: 位置, w: 半径
    var positionRadius: SIMD4<Float>
    /// xyz: 接線, w: ストロークの番号（UInt32 のビット列）
    var tangent: SIMD4<Float>
}

/// ベジェ曲線の 1 区間（3 次ベジェの 4 点。Shaders.metal の BezierSegment と同じレイアウト）。
/// 曲線上の点・太さ・接線は GPU が描くときに計算する
struct BezierSegment {
    /// w: ストロークの番号（UInt32 のビット列）
    var p0: SIMD4<Float>
    var p1: SIMD4<Float>
    var p2: SIMD4<Float>
    var p3: SIMD4<Float>
}

/// ストローク 1 本分の情報（Shaders.metal の StrokeInfo と同じレイアウト。中身が変わったときだけ書き込む）
struct StrokeInfo {
    var model: simd_float4x4 = matrix_identity_float4x4
    var color: SIMD4<Float> = .zero
    /// x: 点の開始位置, y: 点の数, z: 不透明なら 1
    var points: SIMD4<UInt32> = .zero
    /// 制御点の開始位置と数（ControlCategory の順）
    var controlStart: SIMD4<UInt32> = .zero
    var controlCount: SIMD4<UInt32> = .zero
    /// x: ベジェ区間の開始位置, y: 区間の数, z: 最大半径（Float のビット列）
    var segments: SIMD4<UInt32> = .zero
}

/// ベジェ編集の制御点 1 個（32 バイト。Shaders.metal の ControlInstance と同じレイアウト）
struct ControlInstance {
    /// xyz: 中心, w: 大きさ（線なら太さ）
    var centerSize: SIMD4<Float>
    /// xyz: 線の向きと長さ（箱・球なら 0）, w: 下位 8 ビット 色番号, bit 8 金属, bit 9 光なし, 上位 16 ビット ストロークの番号
    var axisStyle: SIMD4<Float>

    init(center: SIMD3<Float>, size: Float, axis: SIMD3<Float> = .zero, color: UInt32, metallic: Bool = false, unlit: Bool = false, slot: Int) {
        centerSize = SIMD4(center, size)
        let style = color | (metallic ? 1 << 8 : 0) | (unlit ? 1 << 9 : 0) | (UInt32(slot) << 16)
        axisStyle = SIMD4(axis, Float(bitPattern: style))
    }
}

/// シェーダーに渡す描き方の指定（Shaders.metal の PassParams と同じレイアウト）
struct PassParams {
    /// 0: 不透明なストロークだけ, 1: すべて
    var mode: UInt32 = 0
    var slotCount: UInt32 = 0
    var category: UInt32 = 0
    var padding: UInt32 = 0
}

struct DrawUniforms {
    var model: simd_float4x4
    var normalMatrix: simd_float4x4
    var color: SIMD4<Float>
    /// x: metallic(0/1), y: unlit(0/1)
    var params: SIMD4<Float>
}

struct ViewUniforms {
    var viewProjection: (simd_float4x4, simd_float4x4)
    var cameraPosition: (SIMD4<Float>, SIMD4<Float>)
}

/// インデックス付きの三角形メッシュ（1 色）
final class GPUMesh: @unchecked Sendable {
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    let indexCount: Int
    let indexType: MTLIndexType
    /// usdz から読んだ場合のベースカラー（リニア RGBA）
    let baseColor: SIMD4<Float>

    init(vertexBuffer: MTLBuffer, indexBuffer: MTLBuffer, indexCount: Int, indexType: MTLIndexType, baseColor: SIMD4<Float>) {
        self.vertexBuffer = vertexBuffer
        self.indexBuffer = indexBuffer
        self.indexCount = indexCount
        self.indexType = indexType
        self.baseColor = baseColor
    }

    convenience init?(vertices: [MeshVertex], indices: [UInt32], baseColor: SIMD4<Float> = .one) {
        guard !vertices.isEmpty, !indices.isEmpty,
            let vb = GPU.device.makeBuffer(bytes: vertices, length: MemoryLayout<MeshVertex>.stride * vertices.count, options: .storageModeShared),
            let ib = GPU.device.makeBuffer(bytes: indices, length: MemoryLayout<UInt32>.stride * indices.count, options: .storageModeShared)
        else { return nil }
        self.init(vertexBuffer: vb, indexBuffer: ib, indexCount: indices.count, indexType: .uint32, baseColor: baseColor)
    }
}

/// 複数のメッシュからなるモデル（usdz を読み込んだもの）
final class GPUModel: @unchecked Sendable {
    let meshes: [GPUMesh]
    init(meshes: [GPUMesh]) { self.meshes = meshes }
}

enum DrawShape {
    case sphere
    case box
    case mesh(GPUMesh)
}

struct DrawItem {
    var shape: DrawShape
    var transform: simd_float4x4
    var color: SIMD4<Float>
    var metallic: Bool = false
    var unlit: Bool = false
    /// 他の半透明をすべて描いた後に描く（中身を包む箱など）
    var drawLast: Bool = false

    var isTranslucent: Bool { color.w < 0.999 }

    /// 球・箱はインスタンス描画でまとめられる
    var isInstanceable: Bool {
        if case .mesh = shape { return false }
        return true
    }
}

struct StrokeDrawItem {
    var slot: Int
    /// 点で描くストローク（描いている途中など、ベジェがないもの）
    var pointRange: Range<Int>
    /// ベジェで描くストローク（GPU で曲線を復元する）
    var segmentRange: Range<Int>
    var maxRadius: Float
    var center: SIMD3<Float>
    var transform: simd_float4x4
    var color: SIMD4<Float>
    var controlRanges: [Range<Int>]

    var isTranslucent: Bool { color.w < 0.999 }

    /// ストロークの表の行（シェーダーが slot で引く）
    var info: StrokeInfo {
        var info = StrokeInfo()
        info.model = transform
        info.color = color
        info.points = SIMD4(UInt32(pointRange.lowerBound), UInt32(pointRange.count), isTranslucent ? 0 : 1, 0)
        info.segments = SIMD4(UInt32(segmentRange.lowerBound), UInt32(segmentRange.count), maxRadius.bitPattern, 0)
        for (k, r) in zip(controlRanges.indices, controlRanges) where k < 4 {
            info.controlStart[k] = UInt32(r.lowerBound)
            info.controlCount[k] = UInt32(r.count)
        }
        return info
    }
}

/// 共有の GPU バッファ（StrokeGPUStore）の、このスナップショット時点の状態
struct SharedBuffers {
    var points: MTLBuffer
    var pointCount: Int
    var segments: MTLBuffer
    var segmentCount: Int
    /// ControlCategory の順
    var controls: [MTLBuffer]
    var controlCounts: [Int]
    /// ストロークの表（StrokeInfo を slot の順に並べたもの。変わったときだけ別のバッファに書き直される）
    var strokeInfo: MTLBuffer
    var slotCount: Int
    /// 制御点の色（ControlInstance の色番号で引く）
    var controlPalette: [SIMD4<Float>]
}

/// インスタンス描画 1 個分（Shaders.metal の InstanceData と同じレイアウト）
struct InstanceData {
    var model: simd_float4x4
    var color: SIMD4<Float>
    var params: SIMD4<Float>  // x: metallic, y: unlit
}

struct RenderSnapshot {
    var items: [DrawItem] = []
    var strokes: [StrokeDrawItem] = []
    var shared: SharedBuffers?
    /// ベジェ編集中なら制御点を描く
    var drawControls = false
}

/// 最新のシーンを描画スレッドへ渡す箱
final class RenderSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = RenderSnapshot()

    func publish(_ s: RenderSnapshot) {
        lock.lock()
        snapshot = s
        lock.unlock()
    }

    func current() -> RenderSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }
}

/// ARKit の環境プローブ（部屋の明るさ・色を表すキューブマップ）
struct EnvironmentProbe: @unchecked Sendable {
    var texture: MTLTexture
    /// プローブ座標 → ワールド座標
    var originFromProbe: simd_float4x4
    /// 更新のたびに増える番号（Renderer が再計算の要否を判断する）
    var version: Int
}

/// 最新の環境プローブを描画スレッドへ渡す箱
final class EnvironmentLightStore: @unchecked Sendable {
    private let lock = NSLock()
    private var probe: EnvironmentProbe?

    func publish(_ p: EnvironmentProbe?) {
        lock.lock()
        probe = p
        lock.unlock()
    }

    func current() -> EnvironmentProbe? {
        lock.lock()
        defer { lock.unlock() }
        return probe
    }
}
