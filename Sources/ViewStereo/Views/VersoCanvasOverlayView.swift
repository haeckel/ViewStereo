import AppKit
import CoreGraphics
import ImageIO
import SwiftUI

/// 立体視状態・`cachedRAFTFlow`・Workbench 状態を一切破棄せず前面に重ねる軽量 2D 裏面（Verso）閲覧オーバーレイ。
struct VersoCanvasOverlayView: View {
    @ObservedObject var vm: ViewStereoViewModel

    @State private var loadedImage: NSImage? = nil
    @State private var isLoadingImage: Bool = false
    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragStartOffset: CGSize = .zero

    private var effectiveScale: CGFloat {
        min(6.0, max(1.0, zoomScale * gestureScale))
    }

    private var reloadToken: String {
        "\(vm.activeVersoURL?.standardizedFileURL.path ?? "")#rot=\(vm.activeVersoAppliedRotationDeg)"
    }

    var body: some View {
        VStack(spacing: 0) {
            versoControlBar

            if vm.activeVersoIsCatalogList {
                catalogListNoticeBanner
            }

            ZStack {
                Color.black.opacity(0.92)

                if let img = loadedImage {
                    GeometryReader { geo in
                        Image(nsImage: img)
                            .interpolation(.high)
                            .antialiased(true)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(effectiveScale)
                            .offset(panOffset)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture()
                                    .onChanged { value in
                                        guard zoomScale > 1.01 else { return }
                                        panOffset = CGSize(
                                            width: dragStartOffset.width + value.translation.width,
                                            height: dragStartOffset.height + value.translation.height
                                        )
                                    }
                                    .onEnded { _ in
                                        dragStartOffset = panOffset
                                    }
                            )
                            .gesture(
                                MagnificationGesture()
                                    .onChanged { val in
                                        gestureScale = val
                                    }
                                    .onEnded { val in
                                        zoomScale = min(6.0, max(1.0, zoomScale * val))
                                        gestureScale = 1.0
                                        if zoomScale <= 1.01 {
                                            resetZoomAndPan()
                                        }
                                    }
                            )
                            .onTapGesture(count: 2) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    if zoomScale > 1.05 {
                                        resetZoomAndPan()
                                    } else {
                                        zoomScale = 2.0
                                    }
                                }
                            }
                    }
                    .clipped()
                } else if isLoadingImage {
                    ProgressView()
                        .controlSize(.large)
                } else {
                    Text(String(localized: "verso_image_load_failed"))
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: reloadToken) {
            await loadOrientedVersoImage()
        }
    }

    private var versoControlBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.image")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.brightAmber)

            Text(vm.activeVersoURL?.lastPathComponent ?? "")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("\(vm.activeVersoAppliedRotationDeg)°")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.brightAmber.opacity(0.18), in: Capsule())
                .foregroundColor(.brightAmber)

            if vm.isAnalyzingVersoOCR {
                HStack(spacing: 4) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(String(localized: "verso_ocr_running_status"))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            // ズームコントロール
            HStack(spacing: 2) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        zoomScale = max(1.0, zoomScale - 0.5)
                        if zoomScale <= 1.01 { resetZoomAndPan() }
                    }
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(zoomScale <= 1.01)

                Button(String(localized: "verso_zoom_fit_button")) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        resetZoomAndPan()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        zoomScale = min(6.0, zoomScale + 0.5)
                    }
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(zoomScale >= 6.0)
            }

            Divider()
                .frame(height: 16)

            // 左 90° / 右 90° 回転
            Button {
                vm.rotateCurrentVerso(by: -90)
            } label: {
                Image(systemName: "rotate.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(String(localized: "verso_rotate_left_tooltip"))
            .disabled(vm.isAnalyzingVersoOCR)

            Button {
                vm.rotateCurrentVerso(by: 90)
            } label: {
                Image(systemName: "rotate.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(String(localized: "verso_rotate_right_tooltip"))
            .disabled(vm.isAnalyzingVersoOCR)

            // 裏面 OCR 再実行
            Button {
                Task {
                    await vm.ensureVersoOCRAnalyzedForCurrentItem(forceReanalyze: true)
                }
            } label: {
                Label(String(localized: "verso_rerun_ocr_button"), systemImage: "text.viewfinder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.isAnalyzingVersoOCR)

            // 表面へ戻る
            Button {
                vm.isShowingVersoOverlay = false
            } label: {
                Label(String(localized: "verso_back_to_front_button"), systemImage: "photo.on.rectangle")
            }
            .buttonStyle(.borderedProminent)
            .tint(.brightAmber)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.95))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var catalogListNoticeBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.brightAmber)
            Text(String(localized: "verso_catalog_list_notice"))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.brightAmber.opacity(0.08))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func resetZoomAndPan() {
        zoomScale = 1.0
        gestureScale = 1.0
        panOffset = .zero
        dragStartOffset = .zero
    }

    private func loadOrientedVersoImage() async {
        guard let url = vm.activeVersoURL else {
            loadedImage = nil
            return
        }
        let rot = vm.activeVersoAppliedRotationDeg
        isLoadingImage = true
        defer { isLoadingImage = false }

        let image: NSImage? = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2800,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let baseCG = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else { return nil }
            let rotated = StereoCardVersoAnalyzer.rotateCGImageClockwise(baseCG, degrees: rot) ?? baseCG
            return NSImage(cgImage: rotated, size: NSSize(width: rotated.width, height: rotated.height))
        }.value

        loadedImage = image
        resetZoomAndPan()
    }
}
