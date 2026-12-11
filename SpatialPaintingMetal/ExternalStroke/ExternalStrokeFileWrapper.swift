//
//  ExternalStrokeFileWrapper.swift
//  SpatialPaintingMetal
//
//  spatial-painting-rpc の ExternalStrokeFileWapper の移植（Documents/StrokeCanvas に保存）
//

import Foundation
import simd
import UIKit
import ImageIO

@MainActor
@Observable
final class ExternalStrokeFileWrapper {
    private let documentDirectory: URL
    private var fileDir: URL
    
    var isFileManagerActive: Bool = false
    
    var planeNormalVector: SIMD3<Float> = SIMD3<Float>(0,0,0)
    var planePoint: SIMD3<Float> = SIMD3<Float>(0,0,0)
    
    init() {
        self.documentDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        fileDir = documentDirectory.appendingPathComponent("StrokeCanvas/")
        // ディレクトリが存在しない場合は作成
        if !FileManager.default.fileExists(atPath: fileDir.path) {
            do {
                try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true, attributes: nil)
                print("Directory created at: \(fileDir.path)")
            } catch {
                print("Error creating directory: \(error)")
            }
        }
    }
    
    /// 外部に保存する
    func writeStroke(strokes : [BezierStroke], displayScale: CGFloat, planeNormalVector: SIMD3<Float>, planePoint: SIMD3<Float>) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let nowDate = Date()
        let jsonFileURL = fileDir.appendingPathComponent("\(formattedDate(nowDate))/strokes.json")
        let imageFileURL = fileDir.appendingPathComponent("\(formattedDate(nowDate))/thumbnail.png")
        do {
            // 先にディレクトリを作成
            let directoryURL = jsonFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true, attributes: nil)
            
            let data = try encoder.encode(strokes.map(\.data))
            try data.write(to: jsonFileURL)
            print("File written to: \(jsonFileURL.path)")
            
            guard let imageData = makePNGData(strokes: strokes, planeNormal: planeNormalVector, planePoint: planePoint, displayScale: displayScale) else {
                print("Error converting image to PNG data")
                return
            }
            try imageData.write(to: imageFileURL)
            print("Image written to: \(imageFileURL.path)")
            //systemSoundPlayer.play(systemSound: .cameraShutterSound)
        } catch {
            print("Error writing file: \(error)")
        }
    }
    
    /// ストロークを削除する
    func deleteStroke(in selectedImageURL: URL) {
        // 選択されたディレクトリの URL を取得
        let selectedURL = selectedImageURL.deletingLastPathComponent()
        do {
            // 選択されたディレクトリを削除
            try FileManager.default.removeItem(at: selectedURL)
            print("Deleted directory at: \(selectedURL.path)")
        } catch {
            print("Error deleting directory: \(error)")
        }
    }
    
    /// ストロークから画像を作る
    private func makePNGData(strokes: [BezierStroke], planeNormal: SIMD3<Float>, planePoint: SIMD3<Float>, displayScale: CGFloat) -> Data? {
        let canvasSize: CGSize = CGSize(width: 1024, height: 1024)
        /*
         let n = normalize(planeNormal)
         let arbitrary: SIMD3<Float> = abs(n.x) < 0.9 ? [1,0,0] : [0,1,0]
         let u = normalize(cross(n, arbitrary)), v = cross(n, u)
         */
        // planeNormal を正規化
        let n: SIMD3<Float> = normalize(planeNormal)
        // ワールドの下向きベクトル
        let worldUp: SIMD3<Float> = SIMD3<Float>(0, -1, 0)
        
        // 1) worldUpを平面に落とした「平面内の上向きvを計算
        var v: SIMD3<Float> = worldUp - n * dot(worldUp, n)
        // もしほとんどゼロベクトル（planeNormalがworldUpと平行）なら
        if length(v) < 1e-6 {
            // 任意の横方向を使う（平面が水平 or ほぼ水平のときのフォールバック）
            v = normalize(cross(n, SIMD3<Float>(1, 0, 0)))
        } else {
            v = normalize(v)
        }
        
        // 2) X軸方向uは外積で
        let u: SIMD3<Float> = normalize(cross(v, n))
        
        // 以降はu,vを使って3D→2D射影
        // 2D射影＋バウンディング計算
        var all2D: [[SIMD2<Float>]] = []
        var minX: Float = Float.greatestFiniteMagnitude
        var maxX: Float = -Float.greatestFiniteMagnitude
        var minY: Float = Float.greatestFiniteMagnitude
        var maxY: Float = -Float.greatestFiniteMagnitude
        for stroke: BezierStroke in strokes {
            var proj: [SIMD2<Float>] = []
            for p: SIMD3<Float> in stroke.points {
                let pProj: SIMD3<Float> = p - dot(p - planePoint, n) * n
                let x: Float = dot(pProj - planePoint, u)
                let y: Float = dot(pProj - planePoint, v)
                proj.append([x,y])
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
            all2D.append(proj)
        }
        
        // スケーリング
        let inset: CGFloat = 50
        let wF: Float = maxX - minX
        let hF: Float = maxY - minY
        let scale: CGFloat = min((canvasSize.width - inset*2)/CGFloat(wF),
                        (canvasSize.height - inset*2)/CGFloat(hF))
        
        // CGContext作成
        guard let cs: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx: CGContext = CGContext(
                data: nil,
                width: Int(canvasSize.width * displayScale),
                height: Int(canvasSize.height * displayScale),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.scaleBy(x: displayScale, y: displayScale)
        ctx.setLineCap(.round)
        ctx.setLineWidth(4)
        
        // 描画
        for (idx, stroke): (Int, BezierStroke) in strokes.enumerated() {
            ctx.setStrokeColor(stroke.activeColor.cgColor)
            let proj: [SIMD2<Float>] = all2D[idx]
            guard proj.count > 1 else { continue }
            ctx.beginPath()
            let first: SIMD2<Float> = proj[0]
            ctx.move(to: CGPoint(
                x: CGFloat(first.x - minX)*scale + inset,
                y: CGFloat(maxY - first.y)*scale + inset
            ))
            for pt: SIMD2<Float> in proj.dropFirst() {
                ctx.addLine(to: CGPoint(
                    x: CGFloat(pt.x - minX)*scale + inset,
                    y: CGFloat(maxY - pt.y)*scale + inset
                ))
            }
            ctx.strokePath()
        }
        
        guard let cgImg: CGImage = ctx.makeImage() else { return nil }
        
        // 90°回転
        //let finalImage = rotateCGImage90Clockwise(cgImg) ?? cgImg
        
        // CGImageDestination で PNG データ化
        let mutableData: CFMutableData = CFDataCreateMutable(nil, 0)!
        guard let dest: CGImageDestination = CGImageDestinationCreateWithData(
            mutableData,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg /*finalImage*/, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutableData as Data
    }
    
    /// CGImageを90°時計回りに回転した新しいCGImageを返す
    func rotateCGImage90Clockwise(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        
        guard
            let colorSpace = image.colorSpace,
            let ctx = CGContext(
                data: nil,
                width: h,               // 幅と高さを反転
                height: w,
                bitsPerComponent: image.bitsPerComponent,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: image.bitmapInfo.rawValue
            )
        else {
            return nil
        }
        
        // 原点を左下（新コンテキストの (0,w)）に移動
        ctx.translateBy(x: 0, y: CGFloat(w))
        // -90° 回転 (radians)
        ctx.rotate(by: -CGFloat.pi/2)
        // 元画像を描画
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }
    
    /// ディレクトリの一覧を取得する
    func listDirs() -> [URL] {
        do {
            let fileManager = FileManager.default
            let directories = try fileManager.contentsOfDirectory(at: fileDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            // ディレクトリのみをフィルタリング
            let dirs = directories.filter { $0.hasDirectoryPath }
            print("Directories found: \(dirs)")
            return dirs
        } catch {
            print("Error listing files: \(error)")
            return []
        }
    }
    
    /// jsonを取得する
    func readStrokes(in dateStr: String) -> [BezierStroke] {
        do {
            let jsonFileURL = fileDir.appendingPathComponent("\(dateStr)/strokes.json")
            let data = try Data(contentsOf: jsonFileURL)
            let decoder = JSONDecoder()
            let strokes = try decoder.decode([BezierStrokeData].self, from: data)
            return strokes.map { BezierStroke(data: $0) }
        }
        catch {
            print("Error reading JSON file: \(error)")
            return []
        }
    }
    
    /// 画像を取得する
    func readImage(in dateStr: String) -> UIImage? {
        let imageFileURL = fileDir.appendingPathComponent("\(dateStr)/thumbnail.png")
        if let imageData = try? Data(contentsOf: imageFileURL) {
            return UIImage(data: imageData)
        } else {
            print("Error reading image file at \(imageFileURL.path)")
            return nil
        }
    }
    
    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: date)
    }
}
