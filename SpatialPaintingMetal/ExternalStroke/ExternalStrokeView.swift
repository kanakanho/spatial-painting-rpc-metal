//
//  ExternalStrokeView.swift
//  SpatialPaintingMetal
//
//  spatial-painting-rpc の ExternalStrokeView の移植
//

import SwiftUI

struct ExternalStrokeView: View {
    @Environment(AppModel.self) private var appModel

    @Environment(\.displayScale) private var displayScale: CGFloat

    @State private var imageURLs: [URL] = []
    @State private var selectedURL: URL?

    @State var fileList: [String] = []
    @State var selectedFile: String = ""

    @State private var isLoading: Bool = false
    @State private var isDeleteMode: Bool = false

    var body: some View {
        VStack {
            if isDeleteMode {
                deleteModeContent
            } else {
                normalModeContent
            }
            Toggle("Delete Mode", isOn: $isDeleteMode)
                .toggleStyle(.button)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { appeared() }
        .onDisappear { disappeared() }
    }

    private func appeared() {
        refreshFileList()
        appModel.externalStrokeFileWrapper.planeNormalVector = appModel.interaction.planeNormalVector
        appModel.externalStrokeFileWrapper.planePoint = appModel.interaction.planePoint
        appModel.externalStrokeFileWrapper.isFileManagerActive = true
    }

    private func disappeared() {
        isLoading = false
        appModel.paintingCanvas.clearTmpStrokes()
        appModel.externalStrokeFileWrapper.isFileManagerActive = false
    }

    // body は 1 つにまとめると型チェックが長くなる（200ms を超えて警告が出る）ので、モードごとに分ける

    /// 削除モード: サムネイルを選んで削除する
    @ViewBuilder private var deleteModeContent: some View {
        VStack(spacing: 0) {
            // サムネイルグリッド
            ThumbnailDeleteGridView(imageURLs: $imageURLs, selectedURL: $selectedURL)
            selectedFileLabel
        }
        .ignoresSafeArea(edges: .bottom)

        Button("Delete File") {
            // 選択されたファイルを削除
            if let selectedImageURL: URL = selectedURL {
                appModel.externalStrokeFileWrapper.deleteStroke(in: selectedImageURL)
            }
            refreshFileList()
            selectedURL = nil
        }
        .padding(.bottom, 20)
    }

    /// 通常モード: 保存・読み込み・確定
    @ViewBuilder private var normalModeContent: some View {
        // 保存
        Button("Save Stroke") {
            appModel.externalStrokeFileWrapper.writeStroke(
                strokes: appModel.paintingCanvas.strokes, displayScale: displayScale, planeNormalVector: .one, planePoint: .one)
            refreshFileList()
            if fileList.count == 1 {
                selectedFile = fileList[0]
            }
        }
        .padding(.top, 20)

        VStack(spacing: 0) {
            // サムネイルグリッド
            ThumbnailGridView(imageURLs: $imageURLs, selectedURL: $selectedURL)
            selectedFileLabel
        }
        .ignoresSafeArea(edges: .bottom)

        // ファイル読み込み
        Toggle("Load Stroke Mode", isOn: $isLoading)
            .toggleStyle(.button)
            .padding(.bottom, 20)
            .onChange(of: isLoading) { loadingChanged() }

        // ロードしたデータの確定
        Button("Confirm Loaded Stroke") { confirmLoadedStrokes() }
            .padding(.bottom, 20)
    }

    /// 選択中のファイル名（下部に表示）
    @ViewBuilder private var selectedFileLabel: some View {
        if let name = selectedURL.map(Self.fileName(of:)) {
            Text("Selected: \(name)")
                .padding()
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
        }
    }

    /// thumbnail.png の URL から、保存先フォルダの名前を取り出す
    private static func fileName(of url: URL) -> String {
        let comps: [String] = url.pathComponents
        return comps[comps.count - 2]
    }

    private func refreshFileList() {
        fileList = appModel.externalStrokeFileWrapper.listDirs().map { $0.lastPathComponent }.sorted(by: >)
        imageURLs = loadThumbnails()
    }

    private func loadingChanged() {
        guard isLoading else {
            appModel.paintingCanvas.clearTmpStrokes()
            return
        }
        if let url = selectedURL {
            selectedFile = Self.fileName(of: url)
        }
        if !selectedFile.isEmpty {
            let strokes: [BezierStroke] = appModel.externalStrokeFileWrapper.readStrokes(in: selectedFile)
            appModel.paintingCanvas.addTmpStrokes(strokes)
        }
    }

    private func confirmLoadedStrokes() {
        appModel.paintingCanvas.confirmTmpStrokes()
        let tmpStrokes = appModel.paintingCanvas.tmpStrokes
        appModel.rpcModel.sendTransformed(affineMatrixs: appModel.coordinateTransforms.affineMatrixs) { affine in
            .addBezierStrokes(.init(strokes: tmpStrokes.map { $0.transferData(affine: affine) }))
        }
        appModel.paintingCanvas.clearTmpStrokes()
        // isLoading を false にしてロードモードを終了
        isLoading = false
    }

    /// Documents/StrokeCanvas 以下をスキャンして thumbnail.png を集める
    private func loadThumbnails() -> [URL] {
        let docDir: URL = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)
            .first!
        let canvasDir: URL = docDir.appendingPathComponent("StrokeCanvas", isDirectory: true)

        var urls: [URL] = []

        for dir: String in fileList {
            let thumb: URL = canvasDir.appendingPathComponent(dir + "/thumbnail.png")
            if FileManager.default.fileExists(atPath: thumb.path) {
                urls.append(thumb)
            }
        }
        return urls
    }
}

/// サムネイル一覧＋選択ビュー
struct ThumbnailGridView: View {
    @Binding var imageURLs: [URL]  // サムネイル画像ファイルの URL 一覧
    @Binding var selectedURL: URL?  // 選択中の画像 URL

    // Adaptive サイズのカラムレイアウト
    private let columns = [
        GridItem(.adaptive(minimum: 100), spacing: 16)
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(imageURLs, id: \.self) { url in
                    if let cg = loadCGImage(from: url) {
                        Button {
                            selectedURL = url
                        } label: {
                            Image(decorative: cg, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 100, height: 100)
                                .clipped()
                                .overlay(
                                    // 選択中はアクセントカラーで枠線
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(
                                            selectedURL == url
                                                ? Color.accentColor
                                                : Color.clear,
                                            lineWidth: 4
                                        )
                                )
                        }
                        .buttonStyle(.plain)  // フォーカス可能に
                    }
                }
            }
            .padding()
        }
    }

    /// URL から CGImage を生成
    private func loadCGImage(from url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url),
            let src = CGImageSourceCreateWithData(data as CFData, nil),
            let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return img
    }
}

/// サムネイル一覧＋選択ビュー
struct ThumbnailDeleteGridView: View {
    @Binding var imageURLs: [URL]  // サムネイル画像ファイルの URL 一覧
    @Binding var selectedURL: URL?  // 選択中の画像 URL

    // Adaptive サイズのカラムレイアウト
    private let columns = [
        GridItem(.adaptive(minimum: 100), spacing: 16)
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(imageURLs, id: \.self) { url in
                    if let cg = loadCGImage(from: url) {
                        Button {
                            selectedURL = url
                        } label: {
                            Image(decorative: cg, scale: 1.0)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 100, height: 100)
                                .clipped()
                                .overlay(
                                    // 選択中はアクセントカラーで枠線
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(
                                            selectedURL == url
                                                ? Color.red
                                                : Color.clear,
                                            lineWidth: 4
                                        )
                                )
                        }
                        .buttonStyle(.plain)  // フォーカス可能に
                    }
                }
            }
            .padding()
        }
    }

    /// URL から CGImage を生成
    private func loadCGImage(from url: URL) -> CGImage? {
        guard let data = try? Data(contentsOf: url),
            let src = CGImageSourceCreateWithData(data as CFData, nil),
            let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return img
    }
}
