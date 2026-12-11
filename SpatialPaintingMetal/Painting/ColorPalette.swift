//
//  ColorPalette.swift
//  SpatialPaintingMetal
//
//  左手の上に出る色・太さのパレット。spatial-painting-rpc の AdvancedColorPalletModel と
//  同じ配置計算を行い、球の位置をワールド座標で保持する。
//

import AVFoundation
import UIKit
import simd

struct ColorBall {
    var id: String
    var hue: Int
    var saturation: Int
    var brightness: Int
    var alpha: Int
    var position: SIMD3<Float>
    var isBasic: Bool
}

struct ToolBall {
    var id: String
    var lineWidth: CGFloat
    var position: SIMD3<Float>
    var isEraser: Bool
}

extension Array where Element == ColorBall {
    func get(withID id: String) -> ColorBall? { first { $0.id == id } }

    func filterByID(containing substring: String, isBasic: Bool = false) -> [ColorBall] {
        guard !substring.isEmpty else { return self }
        return filter { $0.isBasic == isBasic && $0.id.contains(substring) }
    }
}

extension Array where Element == ToolBall {
    func get(withID id: String) -> ToolBall? { first { $0.id == id } }
}

@MainActor
@Observable
final class ColorPalette {
    /// パレット全体が表示されているか
    private(set) var isEnabled: Bool = false

    /// 色玉の基本サイズ（usdz の球は半径 1.5、それを 0.01 倍）
    static let ballRadius: Float = 0.015

    let centerHeight: Float = 0.12
    let localOrigin: SIMD3<Float> = SIMD3(0, 0.21, 0)

    var activeColor: UIColor = .white

    var colorBalls: [ColorBall] = []
    var toolBalls: [ToolBall] = []

    var colorDictionary: [String: UIColor] = [:]

    /// ワールド座標での位置
    var colorPositions: [String: SIMD3<Float>] = [:]
    var toolPositions: [String: SIMD3<Float>] = [:]
    /// 基本色の拡大率（選択中は 1.3 倍）
    var colorScales: [String: Float] = [:]
    /// 表示中のサブカラー（選択した基本色の系統）
    var visibleSubColorIDs: Set<String> = []

    var selectedBasicColorName = ""
    var selectedColorName = "m1"
    var selectedToolName = ""

    let hueDegreesMap: [Character: Int] = ["r": 0, "o": 30, "y": 60, "g": 120, "c": 180, "b": 240, "v": 270, "p": 320]
    let brightnessMap: [Int: Int] = [1: 100, 2: 90, 3: 75, 4: 60, 5: 45, 6: 30]
    let saturationMap: [Int: Int] = [1: 10, 2: 20, 3: 40, 4: 60, 5: 80, 6: 100]

    private var showPlayer: AVAudioPlayer?
    private var shutterPlayer: AVAudioPlayer?
    private var bezierPointPlayer: AVAudioPlayer?
    private var bezierHandlePlayer: AVAudioPlayer?

    init() {
        colorBalls = [
            ColorBall(id: "red", hue: 0, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(-0.21, 0, 0), isBasic: true),
            ColorBall(id: "orange", hue: 30, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(-0.15, 0, 0), isBasic: true),
            ColorBall(id: "yellow", hue: 60, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(-0.09, 0, 0), isBasic: true),
            ColorBall(id: "green", hue: 120, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(-0.03, 0, 0), isBasic: true),
            ColorBall(id: "cyan", hue: 180, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(0.03, 0, 0), isBasic: true),
            ColorBall(id: "blue", hue: 240, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(0.09, 0, 0), isBasic: true),
            ColorBall(id: "violet", hue: 270, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(0.15, 0, 0), isBasic: true),
            ColorBall(id: "pink", hue: 320, saturation: 100, brightness: 100, alpha: 100, position: SIMD3(0.21, 0, 0), isBasic: true),
            ColorBall(id: "m1", hue: 0, saturation: 0, brightness: 100, alpha: 100, position: SIMD3(0, 0.15, 0), isBasic: false),
            ColorBall(id: "m2", hue: 0, saturation: 0, brightness: 75, alpha: 100, position: SIMD3(0, 0.09, 0), isBasic: false),
            ColorBall(id: "m3", hue: 0, saturation: 0, brightness: 60, alpha: 100, position: SIMD3(0, 0.03, 0), isBasic: false),
            ColorBall(id: "m4", hue: 0, saturation: 0, brightness: 45, alpha: 100, position: SIMD3(0, -0.03, 0), isBasic: false),
            ColorBall(id: "m5", hue: 0, saturation: 0, brightness: 30, alpha: 100, position: SIMD3(0, -0.09, 0), isBasic: false),
            ColorBall(id: "m6", hue: 0, saturation: 0, brightness: 0, alpha: 100, position: SIMD3(0, -0.15, 0), isBasic: false),
        ]
        toolBalls = [
            ToolBall(id: "eraser", lineWidth: 0.01, position: SIMD3(0, 0.15, 0), isEraser: true),
            ToolBall(id: "size_1", lineWidth: 0.003, position: SIMD3(0, 0.09, 0), isEraser: false),
            ToolBall(id: "size_2", lineWidth: 0.006, position: SIMD3(0, 0.03, 0), isEraser: false),
            ToolBall(id: "size_3", lineWidth: 0.01, position: SIMD3(0, -0.03, 0), isEraser: false),
            ToolBall(id: "size_4", lineWidth: 0.02, position: SIMD3(0, -0.09, 0), isEraser: false),
            ToolBall(id: "size_5", lineWidth: 0.03, position: SIMD3(0, -0.15, 0), isEraser: false),
        ]
        // サブカラー: 行 = 明るさ, 列 = 彩度（RedColors.usdz などの配置と同じ）
        for char in hueDegreesMap.keys {
            for b in 1...6 {
                for s in 1...6 {
                    let id = "\(char)\(b)_\(s)"
                    let position = SIMD3<Float>(-0.15 + Float(s - 1) * 0.06, 0.15 - Float(b - 1) * 0.06, 0)
                    colorBalls.append(ColorBall(id: id, hue: hueDegreesMap[char]!, saturation: saturationMap[s]!, brightness: brightnessMap[b]!, alpha: 100, position: position, isBasic: false))
                }
            }
        }
        for ball in colorBalls {
            colorDictionary[ball.id] = UIColor(
                hue: CGFloat(ball.hue) / 360,
                saturation: CGFloat(ball.saturation) / 100,
                brightness: CGFloat(ball.brightness) / 100,
                alpha: CGFloat(ball.alpha) / 100
            )
            colorScales[ball.id] = 1
        }
        setupAudio()
    }

    /// 球の大きさ（ToolBall は usdz の大きさに合わせる）
    func toolRadius(_ id: String) -> Float {
        switch id {
        case "size_1": return 0.0075
        case "size_2": return 0.0105
        case "size_3": return 0.0135
        case "size_4": return 0.0165
        case "size_5": return 0.0195
        default: return Self.ballRadius
        }
    }

    func setActiveColor(color: UIColor) {
        activeColor = color
    }

    func colorNames() -> [String] { Array(colorDictionary.keys) }

    func toolNames() -> [String] { toolBalls.map(\.id).filter { $0 != "eraser" } }

    /// いま当たり判定・描画の対象になっている色玉
    var activeColorIDs: [String] {
        colorBalls.filter { $0.isBasic || $0.id.hasPrefix("m") || visibleSubColorIDs.contains($0.id) }.map(\.id)
    }

    func showSubColors(of basicName: String) {
        for cb in colorBalls.filterByID(containing: String(basicName.prefix(1)), isBasic: false) where !cb.id.hasPrefix("m") || basicName.hasPrefix("m") {
            visibleSubColorIDs.insert(cb.id)
        }
    }

    func hideSubColors(of basicName: String) {
        for cb in colorBalls.filterByID(containing: String(basicName.prefix(1)), isBasic: false) {
            visibleSubColorIDs.remove(cb.id)
        }
    }

    func updatePosition(position: SIMD3<Float>, unitVector: SIMD3<Float>, distVector: SIMD3<Float>) {
        var grayscalePosition = localOrigin
        var toolPosition = localOrigin
        let colorPosition = localOrigin + position
        let basicBalls = colorBalls.filter { $0.isBasic }
        let unitVector2 = projectOntoPlane(vector: unitVector, normalVector: SIMD3<Float>(0, 1, 0))
        let distVector2 = projectOntoPlane(vector: distVector, normalVector: SIMD3<Float>(0, 1, 0))
        let yOff = centerHeight
        let offset = SIMD3<Float>(0, yOff, 0)

        for (index, colorBall) in zip(basicBalls.indices, basicBalls) {
            let newPosition = extendedPoint(position + offset, unitVector2, colorBall.position.x)
            if colorBall.position.x > 0 {
                colorPositions[colorBall.id] = newPosition
                if index == basicBalls.index(before: basicBalls.endIndex) { toolPosition += newPosition }
            } else {
                let newPosition2 = extendedPoint(newPosition, distVector2, colorBall.position.x / 1.5)
                colorPositions[colorBall.id] = newPosition2
                if index == basicBalls.startIndex { grayscalePosition += newPosition2 }
            }

            if colorBall.id == selectedBasicColorName {
                for cb in colorBalls.filterByID(containing: String(colorBall.id.prefix(1)), isBasic: false) {
                    let p3 = extendedPoint(colorPosition + SIMD3<Float>(0, cb.position.y + yOff, 0), unitVector2, cb.position.x)
                    if cb.position.x > 0 {
                        colorPositions[cb.id] = p3
                    } else {
                        colorPositions[cb.id] = extendedPoint(p3, distVector2, cb.position.x / 1.5)
                    }
                }
            }
        }

        for colorBall in colorBalls.filterByID(containing: "m", isBasic: false) where colorBall.id.hasPrefix("m") {
            colorPositions[colorBall.id] = grayscalePosition + colorBall.position
        }
        for toolBall in toolBalls {
            toolPositions[toolBall.id] = toolPosition + toolBall.position
        }
    }

    func enable() {
        if !isEnabled { showPlayer?.play() }
        isEnabled = true
    }

    func disable() {
        isEnabled = false
    }

    // MARK: - Sound

    private func setupAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        showPlayer = Self.player("showPallet")
        shutterPlayer = Self.player("shutter")
        bezierPointPlayer = Self.player("bezierPoint")
        bezierHandlePlayer = Self.player("bezierHandle")
    }

    private static func player(_ name: String) -> AVAudioPlayer? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "mp3") else { return nil }
        return try? AVAudioPlayer(contentsOf: url)
    }

    func playCameraShutterSound() { shutterPlayer?.play() }
    func playBezierPointSound() { bezierPointPlayer?.play() }
    func playBezierHandleSound() { bezierHandlePlayer?.play() }
}
