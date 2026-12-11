//
//  StrokeGPUStore.swift
//  SpatialPaintingMetal
//
//  ストロークの点とベジェ編集の制御点を、少数の大きな GPU バッファにまとめて置く。
//  - ストロークごとにバッファを作らない（小さなバッファでも 1 つごとにページ単位で確保されるため）
//  - 不透明なストロークは 1 回の描画命令でまとめて描ける
//  - 変わったストロークの分だけ書き換え、毎フレームの転送はしない
//
//  確保と書き込みは MainActor（InteractionModel の tick）だけで行い、描画スレッドは読むだけ。
//  手放した領域は、描画中のフレームが使い終わるまで待ってから再利用する。
//

import Foundation
import Metal
import simd

/// 大きな GPU バッファを要素単位で切り分けて使う
final class GPUArena<Element> {
    private(set) var buffer: MTLBuffer
    private(set) var capacity: Int
    /// これより後ろは一度も使っていない（描画はここまでを対象にする）
    private(set) var highWater = 0
    private var freeRanges: [Range<Int>] = []
    private var pendingFrees: [(range: Range<Int>, tick: Int)] = []
    private var tick = 0
    private let label: String

    private var stride: Int { MemoryLayout<Element>.stride }

    /// 手放してから再利用するまでの tick 数（約 11 ms × 30。描画中のフレームが使い終わるのを待つ）
    private static var reuseDelayTicks: Int { 30 }

    init(initialCapacity: Int, label: String) {
        self.capacity = initialCapacity
        self.label = label
        self.buffer = GPUArena.makeBuffer(capacity: initialCapacity, label: label)
    }

    private static func makeBuffer(capacity: Int, label: String) -> MTLBuffer {
        let b = GPU.device.makeBuffer(length: max(capacity, 1) * MemoryLayout<Element>.stride, options: .storageModeShared)!
        b.label = label
        return b
    }

    /// `elements` を書き込んだ領域を返す
    func store(_ elements: [Element]) -> Range<Int> {
        guard !elements.isEmpty else { return 0..<0 }
        let range = allocate(elements.count)
        elements.withUnsafeBytes { raw in
            (buffer.contents() + range.lowerBound * stride).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
        }
        return range
    }

    /// 領域を手放す（すぐには再利用しない）
    func release(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        pendingFrees.append((range, tick))
    }

    /// tick ごとに呼ぶ。十分に時間がたった領域を再利用できるようにする
    func advance() {
        tick &+= 1
        guard let first = pendingFrees.first, tick - first.tick >= Self.reuseDelayTicks else { return }
        let ready = pendingFrees.prefix { tick - $0.tick >= Self.reuseDelayTicks }
        pendingFrees.removeFirst(ready.count)
        for item in ready { insertFree(item.range) }
        // 末尾が空いたら highWater を下げる（描画の対象を減らす）
        while let last = freeRanges.last, last.upperBound == highWater {
            highWater = last.lowerBound
            freeRanges.removeLast()
        }
    }

    /// 使用範囲（highWater）までのうち、使われていない要素の数（手放した領域と、再利用待ちの領域）
    var unusedCount: Int {
        freeRanges.reduce(0) { $0 + $1.count } + pendingFrees.reduce(0) { $0 + $1.range.count }
    }

    /// 穴が多すぎて、詰め直したほうがよいか（描画は使用範囲全体を対象にするので、穴の分も毎フレーム読み飛ばしている）
    var needsCompaction: Bool {
        let unused = unusedCount
        return unused >= Self.compactionMinUnused && unused * 4 >= highWater
    }

    /// 詰め直すのは、使われていない要素がこの数以上、かつ使用範囲の 1/4 以上のとき
    private static var compactionMinUnused: Int { 4096 }

    /// 生きている領域を新しいバッファの先頭から隙間なく並べ直し、新しい位置を同じ順で返す。
    /// 古いバッファは書き換えない（描画中のフレームや前のスナップショットがまだ読んでいる）ので、
    /// 再利用待ちを待たずに全部の空きをすぐ使える。
    func compact(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let live = ranges.reduce(0) { $0 + $1.count }
        let newBuffer = GPUArena.makeBuffer(capacity: capacity, label: label)
        var cursor = 0
        var result: [Range<Int>] = []
        result.reserveCapacity(ranges.count)
        for range in ranges {
            guard !range.isEmpty else { result.append(0..<0); continue }
            (newBuffer.contents() + cursor * stride).copyMemory(from: buffer.contents() + range.lowerBound * stride,
                                                              byteCount: range.count * stride)
            result.append(cursor..<(cursor + range.count))
            cursor += range.count
        }
        assert(cursor == live)
        buffer = newBuffer
        highWater = cursor
        freeRanges.removeAll()
        pendingFrees.removeAll()
        return result
    }

    private func allocate(_ count: Int) -> Range<Int> {
        // 最初に収まる空き領域
        if let i = freeRanges.firstIndex(where: { $0.count >= count }) {
            let r = freeRanges[i]
            let result = r.lowerBound..<(r.lowerBound + count)
            if r.count == count { freeRanges.remove(at: i) } else { freeRanges[i] = result.upperBound..<r.upperBound }
            return result
        }
        if highWater + count > capacity { grow(toFit: highWater + count) }
        let result = highWater..<(highWater + count)
        highWater += count
        return result
    }

    /// 大きなバッファを作って中身を写す。位置（オフセット）は変わらない。
    /// 古いバッファは、それを参照しているスナップショットと描画中のフレームが手放せば解放される。
    private func grow(toFit needed: Int) {
        var newCapacity = capacity * 2
        while newCapacity < needed { newCapacity *= 2 }
        let newBuffer = GPUArena.makeBuffer(capacity: newCapacity, label: label)
        newBuffer.contents().copyMemory(from: buffer.contents(), byteCount: highWater * stride)
        buffer = newBuffer
        capacity = newCapacity
    }

    private func insertFree(_ range: Range<Int>) {
        let i = freeRanges.firstIndex { $0.lowerBound > range.lowerBound } ?? freeRanges.count
        freeRanges.insert(range, at: i)
        // 隣と結合する
        if i + 1 < freeRanges.count, freeRanges[i].upperBound == freeRanges[i + 1].lowerBound {
            freeRanges[i] = freeRanges[i].lowerBound..<freeRanges[i + 1].upperBound
            freeRanges.remove(at: i + 1)
        }
        if i > 0, freeRanges[i - 1].upperBound == freeRanges[i].lowerBound {
            freeRanges[i - 1] = freeRanges[i - 1].lowerBound..<freeRanges[i].upperBound
            freeRanges.remove(at: i)
        }
    }
}

/// 1 本のストロークが GPU 上に持っている領域
final class StrokeGPUEntry {
    let slot: Int
    var version: Int = -1
    var pointRange: Range<Int> = 0..<0
    var segmentRange: Range<Int> = 0..<0
    /// 点の平均（半透明の並べ替えに使う）
    var center: SIMD3<Float> = .zero
    /// 制御点（ControlCategory の順）と、それを作ったときの状態
    var controlRanges: [Range<Int>] = Array(repeating: 0..<0, count: ControlCategory.allCases.count)
    var controlKey: [Int]? = nil
    fileprivate var touched = false
    fileprivate(set) var released = false

    init(slot: Int) { self.slot = slot }
}

/// ストロークの形のデータ
enum StrokeGeometry {
    /// 点の列（ベジェがないストローク）
    case points([StrokeVertex])
    /// ベジェの区間（曲線は GPU で復元する）
    case bezier([BezierSegment])
}

/// 制御点の種類（種類ごとにメッシュと描き方が違う）
enum ControlCategory: Int, CaseIterable {
    case opaqueBox = 0
    case opaqueSphere = 1
    case translucentBox = 2
}

@MainActor
final class StrokeGPUStore {
    let points = GPUArena<StrokeVertex>(initialCapacity: 16 * 1024, label: "StrokePoints")
    let segments = GPUArena<BezierSegment>(initialCapacity: 16 * 1024, label: "StrokeBezierSegments")
    let controls = ControlCategory.allCases.map { GPUArena<ControlInstance>(initialCapacity: 16 * 1024, label: "ControlPoints\($0.rawValue)") }

    private var entries: [ObjectIdentifier: StrokeGPUEntry] = [:]
    private var freeSlots: [Int] = []
    private(set) var slotCount = 0

    /// 形が変わっていれば書き直して、そのストロークの領域を返す
    func entry(for stroke: BezierStroke, makeGeometry: (_ slot: Int) -> StrokeGeometry) -> StrokeGPUEntry? {
        var entry = stroke.gpuEntry
        if entry == nil || entry!.released {
            entry = StrokeGPUEntry(slot: takeSlot())
            stroke.gpuEntry = entry
            entries[ObjectIdentifier(entry!)] = entry
        }
        guard let entry else { return nil }
        entry.touched = true
        if entry.version != stroke.version {
            points.release(entry.pointRange)
            segments.release(entry.segmentRange)
            entry.pointRange = 0..<0
            entry.segmentRange = 0..<0
            switch makeGeometry(entry.slot) {
            case .points(let vertices):
                entry.pointRange = points.store(vertices)
                entry.center = vertices.isEmpty ? .zero
                    : vertices.reduce(SIMD3<Float>.zero) { $0 + $1.positionRadius.xyz3 } / Float(vertices.count)
            case .bezier(let list):
                entry.segmentRange = segments.store(list)
                entry.center = list.isEmpty ? .zero
                    : list.reduce(SIMD3<Float>.zero) { $0 + $1.p0.xyz3 + $1.p3.xyz3 } / Float(list.count * 2)
            }
            entry.version = stroke.version
        }
        return entry.pointRange.count >= 2 || !entry.segmentRange.isEmpty ? entry : nil
    }

    /// tick の最初（スナップショットを作る前）に呼ぶ。穴が多いバッファを詰め直す
    func beginTick() {
        let live = Array(entries.values)
        if points.needsCompaction {
            for (entry, range) in zip(live, points.compact(live.map(\.pointRange))) { entry.pointRange = range }
        }
        if segments.needsCompaction {
            for (entry, range) in zip(live, segments.compact(live.map(\.segmentRange))) { entry.segmentRange = range }
        }
        for category in ControlCategory.allCases where controls[category.rawValue].needsCompaction {
            let ranges = controls[category.rawValue].compact(live.map { $0.controlRanges[category.rawValue] })
            for (entry, range) in zip(live, ranges) { entry.controlRanges[category.rawValue] = range }
        }
    }

    /// 制御点を `key` が変わったときだけ書き直す
    func updateControls(_ entry: StrokeGPUEntry, key: [Int], build: () -> [[ControlInstance]]) {
        guard entry.controlKey != key else { return }
        releaseControls(entry)
        let lists = build()
        for category in ControlCategory.allCases {
            entry.controlRanges[category.rawValue] = controls[category.rawValue].store(lists[category.rawValue])
        }
        entry.controlKey = key
    }

    func releaseAllControls() {
        for entry in entries.values where entry.controlKey != nil { releaseControls(entry) }
    }

    /// tick の最後に呼ぶ。今回描かなかったストローク（消えたもの）の領域を手放す
    func endTick() {
        for (id, entry) in entries {
            if entry.touched {
                entry.touched = false
            } else {
                points.release(entry.pointRange)
                segments.release(entry.segmentRange)
                releaseControls(entry)
                entry.released = true
                freeSlots.append(entry.slot)
                entries.removeValue(forKey: id)
            }
        }
        points.advance()
        segments.advance()
        controls.forEach { $0.advance() }
    }

    private func releaseControls(_ entry: StrokeGPUEntry) {
        for category in ControlCategory.allCases {
            controls[category.rawValue].release(entry.controlRanges[category.rawValue])
            entry.controlRanges[category.rawValue] = 0..<0
        }
        entry.controlKey = nil
    }

    private func takeSlot() -> Int {
        if let s = freeSlots.popLast() { return s }
        slotCount += 1
        return slotCount - 1
    }
}
