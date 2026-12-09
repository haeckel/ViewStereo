import AppKit
import StereoStudioCore
import SwiftUI

// MARK: - StereoCardWorkbenchView

struct StereoCardWorkbenchView: View {
    @ObservedObject var vm: ViewStereoViewModel
    @StateObject private var session: StereoWorkbenchSession
    @ObservedObject private var settings = ViewStereoSettings.shared
    @State private var splitRatio: CGFloat = 0.5
    @State private var hoveredGuide: WorkbenchGuideHandle? = nil
    @State private var initialDisplayMode: StereoDisplayMode? = nil
    var onClose: () -> Void

    private var inspectorWidth: CGFloat {
        settings.useLargeTextMode ? 450 : 400
    }

    init(vm: ViewStereoViewModel, onClose: @escaping () -> Void = {}) {
        self.vm = vm
        self.onClose = onClose
        _session = StateObject(wrappedValue: StereoWorkbenchSession(vm: vm))
    }

    var body: some View {
        VStack(spacing: 0) {
            topWorkbenchBar
            Divider().opacity(0.3)

            HStack(spacing: 0) {
                // 左メイン領域（同時分割／Card／Window）
                workbenchCanvasArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)
                    .background(Color(red: 0.08, green: 0.08, blue: 0.09))

                Divider().opacity(0.35)

                // 右インスペクター（Anti-Jitter 固定幅）
                workbenchInspectorPanel
                    .frame(width: inspectorWidth, alignment: .topLeading)
                    .layoutPriority(2)
                    .clipped()
                    .background(Color(red: 0.11, green: 0.11, blue: 0.13))
            }

            Divider().opacity(0.3)
            bottomWorkbenchFooter
        }
        .preferredColorScheme(.dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await session.loadCurrentVMState()
        }
        .onAppear {
            initialDisplayMode = vm.displayMode
            vm.activeWorkbenchSession = session
        }
        .onDisappear {
            if vm.activeWorkbenchSession === session {
                vm.activeWorkbenchSession = nil
            }
            if session.isDirty {
                session.saveCurrentChangesToQueue()
            }
            if let savedMode = initialDisplayMode, vm.displayMode != savedMode {
                vm.displayMode = savedMode
            }
        }
        .overlay(hiddenShortcutButtons)
    }

    // MARK: - Top Bar

    private var topWorkbenchBar: some View {
        HStack(spacing: 12) {
            // ナビゲーション
            HStack(spacing: 4) {
                Button {
                    session.navigatePrevious()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .customTooltip(String(localized: "Previous Image") + " (⌘←)")

                Button {
                    session.navigateNext()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .customTooltip(String(localized: "Next Image") + " (⌘→)")
            }

            // アイテム位置とファイル名
            HStack(spacing: 6) {
                if session.totalItemCount > 0 {
                    Text("\(session.currentItemIndex + 1) / \(session.totalItemCount)")
                        .appSystemFont(size: 11.5, weight: .bold, design: .monospaced)
                        .foregroundColor(.brightAmber)
                }

                Text(session.currentFileName.isEmpty ? String(localized: "No Card Open") : session.currentFileName)
                    .appSystemFont(size: 12, weight: .semibold)
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 260, alignment: .leading)
            }

            Divider().frame(height: 18)

            // 表示レイアウト切替（Window / Split / Card Guides）
            Picker("Layout Mode", selection: $session.layoutMode) {
                ForEach(WorkbenchLayoutMode.allCases) { mode in
                    Label(LocalizedStringKey(mode.rawValue), systemImage: mode.iconName)
                        .tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 250)

            Spacer()

            // バックグラウンド保存中バッジ
            if session.saveQueue.pendingCount > 0 {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text(String(format: String(localized: "Saving (%d in background)..."), session.saveQueue.pendingCount))
                        .appSystemFont(size: 10.5, weight: .medium)
                        .foregroundColor(.brightTeal)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.brightTeal.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            // キャンセルボタン
            Button {
                session.cancelAndDiscardChanges()
                onClose()
            } label: {
                HStack(spacing: 5) {
                    Text("Cancel")
                        .appSystemFont(size: 12, weight: .semibold)
                    Text("Esc")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
                .foregroundColor(.white.opacity(0.9))
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.1), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .customTooltip(String(localized: "Discard Changes & Close") + " (Esc)")

            // 完了ボタン（右端のプライマリアクション）
            Button {
                if session.isDirty {
                    session.saveCurrentChangesToQueue()
                }
                onClose()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .appSystemFont(size: 12.5, weight: .bold)
                    Text("Done")
                        .appSystemFont(size: 12, weight: .bold)
                    Text("⌘↵")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                }
                .foregroundColor(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
                .background(Color.brightAmber, in: Capsule())
                .shadow(color: Color.brightAmber.opacity(0.28), radius: 6, y: 1)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .customTooltip(String(localized: "Finish Editing & Return to Main View") + " (⌘↵)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.28))
    }

    // MARK: - Main Canvas Area (Split / Card / Window)

    private var workbenchCanvasArea: some View {
        GeometryReader { geo in
            let totalH = geo.size.height
            switch session.layoutMode {
            case .cardOnly:
                cardCanvasView(size: geo.size)
            case .windowOnly:
                stereoWindowCanvasView(size: geo.size)
            case .split:
                let clampedRatio = min(0.75, max(0.25, splitRatio))
                let topH = totalH * clampedRatio
                let botH = totalH - topH - 6

                VStack(spacing: 0) {
                    stereoWindowCanvasView(size: CGSize(width: geo.size.width, height: topH))
                        .frame(height: topH)

                    // ドラッグ仕切りバー
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 6)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    let nextH = topH + value.translation.height
                                    splitRatio = min(0.75, max(0.25, nextH / max(1.0, totalH)))
                                }
                        )

                    cardCanvasView(size: CGSize(width: geo.size.width, height: botH))
                        .frame(height: botH)
                }
            }
        }
    }

    // MARK: - Card & Mask Canvas

    private func cardCanvasView(size: CGSize) -> some View {
        ZStack {
            Color(white: session.previewStyle == .whiteCutout ? 0.94 : 0.10)

            if let img = session.renderedCardImage {
                let imgRect = fitRect(
                    contentSize: img.size,
                    in: size,
                    padding: 14
                )

                ZStack(alignment: .topLeading) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: imgRect.width, height: imgRect.height)
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)

                    // 6本ガイド線 ＆ リアルタイム アーチ曲線
                    if session.toolMode == .adjustGuides {
                        guidesAndArchOverlayCanvas(size: imgRect.size)
                            .allowsHitTesting(false)
                    }

                    // SAM ポイントのオーバーレイ
                    if !session.points.isEmpty {
                        samPointsOverlayCanvas(size: imgRect.size)
                            .allowsHitTesting(false)
                    }

                    // ガイドドラッグ＆クリック用ジェスチャ
                    Color.clear
                        .contentShape(Rectangle())
                        .frame(width: imgRect.width, height: imgRect.height)
                        .onContinuousHover { phase in
                            guard session.toolMode == .adjustGuides else {
                                if hoveredGuide != nil { hoveredGuide = nil }
                                return
                            }
                            switch phase {
                            case .active(let pt):
                                hoveredGuide = hitTestGuide(at: pt, size: imgRect.size)
                            case .ended:
                                hoveredGuide = nil
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                                .onChanged { value in
                                    if session.toolMode == .adjustGuides {
                                        handleGuideDragChanged(value: value, in: imgRect.size)
                                    }
                                }
                                .onEnded { value in
                                    if session.toolMode == .adjustGuides {
                                        handleGuideDragEnded(in: imgRect.size, endLocation: value.location)
                                    } else {
                                        handleCanvasClick(at: value.location, in: imgRect.size)
                                    }
                                }
                        )
                }
                .frame(width: imgRect.width, height: imgRect.height)
                .position(x: imgRect.midX, y: imgRect.midY)
            } else if session.isLoadingCard || vm.isProcessing {
                VStack(spacing: 12) {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text("Loading & Analyzing Stereoview Card...")
                        .appSystemFont(size: 13, weight: .bold)
                        .foregroundColor(.white)
                    if !session.currentFileName.isEmpty {
                        Text(session.currentFileName)
                            .appSystemFont(size: 11, design: .monospaced)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(24)
                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
            } else if session.isPreparingEmbedding {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Preparing SAM 2.1 Mask..."))
                        .appSystemFont(size: 11.5, weight: .semibold)
                        .foregroundColor(.brightBlue)
                }
                .padding(16)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary)
                    Text("No Stereoview Card Mount Context")
                        .appSystemFont(size: 12.5, weight: .semibold)
                        .foregroundColor(.secondary)
                    Text("Double-click a stereoview card image in the file browser.")
                        .appSystemFont(size: 11)
                        .foregroundColor(.secondary.opacity(0.8))
                }
            }
        }
        .overlay(alignment: .topLeading) {
            if session.layoutMode == .split {
                Text("2. Card Guides (Cyan = L / Green = R)")
                    .appSystemFont(size: 10, weight: .semibold)
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
    }

    // MARK: - Stereo Window Canvas

    private func stereoWindowCanvasView(size: CGSize) -> some View {
        ZStack {
            Color(red: 0.05, green: 0.05, blue: 0.06)

            if let img = session.renderedStereoImage {
                let imgRect = fitRect(contentSize: img.size, in: size, padding: 12)

                VStack(spacing: 6) {
                    ZStack {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: imgRect.width, height: imgRect.height)
                            .shadow(color: .black.opacity(0.4), radius: 8, y: 2)

                        if session.stereoPreviewMode == .anaglyph && (session.guideTopArchRatio > 0.005 || session.guideBotRoundRatio > 0.005) {
                            let archParams = StereoCardSegmenter.makeGuideArchParams(
                                topRyRatio: session.guideTopArchRatio,
                                botRyRatio: session.guideBotRoundRatio
                            )
                            let contourPath = makeArchContourPath(
                                in: CGRect(origin: .zero, size: imgRect.size),
                                params: archParams
                            )
                            ZStack {
                                contourPath
                                    .stroke(Color.black.opacity(0.9), lineWidth: 2.2)
                                contourPath
                                    .stroke(Color.white.opacity(0.95), style: StrokeStyle(lineWidth: 1.4, dash: [6, 4]))
                            }
                            .frame(width: imgRect.width, height: imgRect.height)
                            .allowsHitTesting(false)
                        }
                    }

                    // ウィンドウ違反アラート
                    if session.hasWindowViolationRisk {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text("Stereo Window Violation Risk: Subject crosses frame edge")
                                .appSystemFont(size: 11, weight: .semibold)
                                .foregroundColor(.orange)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .position(x: size.width * 0.5, y: size.height * 0.5)
            } else if session.isLoadingCard || vm.isProcessing {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Analyzing & Rectifying Stereo Window...")
                        .appSystemFont(size: 11)
                        .foregroundColor(.secondary)
                }
            } else {
                Text("Stereo Window preview will appear here.")
                    .appSystemFont(size: 12)
                    .foregroundColor(.secondary.opacity(0.7))
            }
        }
        .overlay(alignment: .topLeading) {
            if session.layoutMode == .split {
                Text("1. Stereo Window")
                    .appSystemFont(size: 10, weight: .semibold)
                    .foregroundColor(.brightAmber)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
    }

    // MARK: - Right Inspector Panel (Anti-Jitter)

    private var workbenchInspectorPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                // Section 1: STEREO WINDOW
                stereoWindowSection
                    .padding(12)
                    .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )

                // Section 2: CROP & MASK
                maskAndGuidesSection
                    .padding(12)
                    .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )

                // Shortcuts quick reference
                shortcutsHintCard
            }
            .frame(width: inspectorWidth - 24, alignment: .topLeading)
            .padding(12)
        }
        .frame(width: inspectorWidth, alignment: .topLeading)
    }

    private var shortcutsHintCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "keyboard")
                    .appSystemFont(size: 10.5)
                    .foregroundColor(.secondary)
                Text("SHORTCUTS")
                    .appSystemFont(size: 10, weight: .bold)
                    .foregroundColor(.secondary)
            }
            VStack(spacing: 4) {
                shortcutRow(key: "← / →", label: "Shift Window")
                shortcutRow(key: "⇧← / ⇧→", label: "Fast Shift")
                shortcutRow(key: "X", label: "Swap Left / Right")
                shortcutRow(key: "I", label: "Invert Negative")
                shortcutRow(key: "V", label: "Anaglyph / SBS")
                shortcutRow(key: "Space", label: "Cutout Preview")
                shortcutRow(key: "⌘← / ⌘→", label: "Previous Image")
                shortcutRow(key: "⌘Z", label: "Undo")
                shortcutRow(key: "⇧⌘Z", label: "Redo")
                shortcutRow(key: "Esc", label: "Done")
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.06), lineWidth: 1)
        )
    }

    private func shortcutRow(key: String, label: LocalizedStringKey) -> some View {
        HStack {
            Text(label)
                .appSystemFont(size: 10.5)
                .foregroundColor(.secondary)
            Spacer()
            Text(key)
                .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                .foregroundColor(.white.opacity(0.8))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var maskAndGuidesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "rectangle.split.2x2")
                    .foregroundColor(.brightBlue)
                Text("2. CROP & MASK (G)")
                    .appSystemFont(size: 12, weight: .bold)
                Spacer()
            }

            // ツールモードピッカー
            Picker("Tool Mode", selection: $session.toolMode) {
                Label(String(localized: "Guides (G)"), systemImage: "rectangle.split.2x2")
                    .tag(MaskEditorToolMode.adjustGuides)
                Label(String(localized: "+ Photo"), systemImage: "plus.circle.fill")
                    .tag(MaskEditorToolMode.positivePoint)
                Label(String(localized: "- Mount"), systemImage: "minus.circle.fill")
                    .tag(MaskEditorToolMode.negativePoint)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: session.toolMode) { _, newMode in
                if newMode != .adjustGuides {
                    session.isDirectGuideMaskActive = false
                }
            }

            // ガイド枠から直接マスク生成
            Button {
                session.toggleDirectGuideMask()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: session.isDirectGuideMaskActive ? "checkmark.seal.fill" : "square.dashed.inset.filled")
                    Text("Generate from Guides")
                    Text("D")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 4)
                        .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(StereoTintedButtonStyle(accent: session.isDirectGuideMaskActive ? .green : .secondary, compact: true, fullWidth: true))

            // SAM 3 による自動再検出
            Button {
                session.runSAM3Redetect()
            } label: {
                HStack(spacing: 5) {
                    if session.isInferring {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "sparkles.rectangle.stack")
                    }
                    Text("Re-detect with SAM 3")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.brightAmber)
            .controlSize(.small)
            .disabled(session.isInferring || !session.isSAM3Available)
            .customTooltip(
                session.isSAM3Available
                    ? String(localized: "Re-detect left/right photo regions using SAM 3 (\"photo\" prompt)")
                    : String(localized: "SAM 3 models not found in Application Support/ViewStereo/Models/")
            )

            Toggle(isOn: $session.lockEqualGuideWidth) {
                Text("Lock Equal Width")
                    .appSystemFont(size: 11)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .onChange(of: session.lockEqualGuideWidth) { _, locked in
                if locked {
                    session.equalizeGuideWidthsIfNeeded()
                }
            }

            // 上アーチ
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("Top Arch")
                        .appSystemFont(size: 11, weight: .medium)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Top Arch"))
                        let next = max(0.0, ((session.guideTopArchRatio - 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideTopArchRatio = next
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "minus")
                            .appSystemFont(size: 9, weight: .bold)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideTopArchRatio <= 0.0)

                    Text(String(format: "%.1f%%", session.guideTopArchRatio * 100.0))
                        .appSystemFont(size: 10.5, design: .monospaced)
                        .frame(minWidth: 38, alignment: .trailing)

                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Top Arch"))
                        let next = min(0.50, ((session.guideTopArchRatio + 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideTopArchRatio = next
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "plus")
                            .appSystemFont(size: 9, weight: .bold)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideTopArchRatio >= 0.50)
                }
                Slider(
                    value: $session.guideTopArchRatio,
                    in: 0.0...0.50,
                    step: 0.001,
                    onEditingChanged: { editing in
                        if editing {
                            session.pushCurrentSnapshot(actionName: String(localized: "Top Arch"))
                        } else {
                            session.commitGuideMaskChange()
                        }
                    }
                )
                .tint(.brightBlue)
                .onChange(of: session.guideTopArchRatio) { _, _ in
                    session.applyDirectGuideMask(recordUndo: false, syncToViewModel: false)
                }
            }

            // 下角丸
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text("Bottom Round")
                        .appSystemFont(size: 11, weight: .medium)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Bottom Round"))
                        let next = max(0.0, ((session.guideBotRoundRatio - 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideBotRoundRatio = next
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "minus")
                            .appSystemFont(size: 9, weight: .bold)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideBotRoundRatio <= 0.0)

                    Text(String(format: "%.1f%%", session.guideBotRoundRatio * 100.0))
                        .appSystemFont(size: 10.5, design: .monospaced)
                        .frame(minWidth: 38, alignment: .trailing)

                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Bottom Round"))
                        let next = min(0.50, ((session.guideBotRoundRatio + 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideBotRoundRatio = next
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "plus")
                            .appSystemFont(size: 9, weight: .bold)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideBotRoundRatio >= 0.50)
                }
                Slider(
                    value: $session.guideBotRoundRatio,
                    in: 0.0...0.50,
                    step: 0.001,
                    onEditingChanged: { editing in
                        if editing {
                            session.pushCurrentSnapshot(actionName: String(localized: "Bottom Round"))
                        } else {
                            session.commitGuideMaskChange()
                        }
                    }
                )
                .tint(.brightBlue)
                .onChange(of: session.guideBotRoundRatio) { _, _ in
                    session.applyDirectGuideMask(recordUndo: false, syncToViewModel: false)
                }
            }

            // 内側インセット (0% 〜 3%)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(LocalizedStringKey("Inner Inset"))
                        .appSystemFont(size: 11, weight: .medium)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        let next = max(0.0, ((session.guideInsetRatio - 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideInsetRatio = next
                        session.applyDirectGuideMask(recordUndo: true, syncToViewModel: false)
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideInsetRatio <= 0.0)

                    Text(String(format: "%.1f%%", session.guideInsetRatio * 100.0))
                        .appSystemFont(size: 11, weight: .semibold, design: .monospaced)
                        .foregroundColor(.primary)
                        .frame(minWidth: 38, alignment: .center)

                    Button {
                        let next = min(0.03, ((session.guideInsetRatio + 0.001) * 1000.0).rounded() / 1000.0)
                        session.guideInsetRatio = next
                        session.applyDirectGuideMask(recordUndo: true, syncToViewModel: false)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideInsetRatio >= 0.03)
                }
                Slider(
                    value: $session.guideInsetRatio,
                    in: 0.0...0.03,
                    onEditingChanged: { editing in
                        if !editing {
                            session.applyDirectGuideMask(recordUndo: true, syncToViewModel: false)
                        }
                    }
                )
                .tint(.brightBlue)
                .onChange(of: session.guideInsetRatio) { _, _ in
                    session.applyDirectGuideMask(recordUndo: false, syncToViewModel: false)
                }
            }

            // カード傾き補正 (-15.0° 〜 +15.0°、初期値は Stage 0 の自動補正値)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(LocalizedStringKey("Card Tilt"))
                        .appSystemFont(size: 11, weight: .medium)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Card Tilt"))
                        session.guideSkewAngleDeg = session.autoDeskewAngleDeg
                        session.applyPreviewRotation()
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 9, weight: .semibold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(abs(session.guideSkewAngleDeg - session.autoDeskewAngleDeg) < 0.01)

                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Card Tilt"))
                        let next = max(-15.0, ((session.guideSkewAngleDeg - 0.1) * 10.0).rounded() / 10.0)
                        session.guideSkewAngleDeg = next
                        session.applyPreviewRotation()
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "minus")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideSkewAngleDeg <= -15.0)

                    Text(String(format: "%+.1f°", session.guideSkewAngleDeg))
                        .appSystemFont(size: 11, weight: .semibold, design: .monospaced)
                        .foregroundColor(.primary)
                        .frame(minWidth: 46, alignment: .center)

                    Button {
                        session.pushCurrentSnapshot(actionName: String(localized: "Card Tilt"))
                        let next = min(15.0, ((session.guideSkewAngleDeg + 0.1) * 10.0).rounded() / 10.0)
                        session.guideSkewAngleDeg = next
                        session.applyPreviewRotation()
                        session.commitGuideMaskChange()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(session.guideSkewAngleDeg >= 15.0)
                }
                Slider(
                    value: $session.guideSkewAngleDeg,
                    in: -15.0...15.0,
                    step: 0.1,
                    onEditingChanged: { editing in
                        if editing {
                            session.pushCurrentSnapshot(actionName: String(localized: "Card Tilt"))
                        } else {
                            session.commitGuideMaskChange()
                        }
                    }
                )
                .tint(.brightBlue)
                .onChange(of: session.guideSkewAngleDeg) { _, _ in
                    session.applyPreviewRotation()
                }
            }

            // プレビュースタイル切替
            HStack {
                Text("Preview:")
                    .appSystemFont(size: 11, weight: .medium)
                    .foregroundColor(.secondary)
                Spacer()
                Picker("Preview Style", selection: $session.previewStyle) {
                    Text("Overlay").tag(MaskEditorPreviewStyle.overlay)
                    Text("White Cutout").tag(MaskEditorPreviewStyle.whiteCutout)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 210)
                .fixedSize()
                .transaction { $0.animation = nil }
            }
        }
    }

    private var stereoWindowSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "eyeglasses")
                    .foregroundColor(.brightAmber)
                Text("1. STEREO WINDOW (←/→)")
                    .appSystemFont(size: 12, weight: .bold)
                Spacer()
            }

            // プレビュー方式 (Anaglyph / SBS)
            Picker("Stereo Preview", selection: $session.stereoPreviewMode) {
                Label(String(localized: "Anaglyph (V)"), systemImage: "eyeglasses")
                    .tag(WorkbenchStereoPreviewMode.anaglyph)
                Label(String(localized: "SBS"), systemImage: "rectangle.split.2x1")
                    .tag(WorkbenchStereoPreviewMode.sbs)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: session.stereoPreviewMode) { _, newMode in
                session.vm.displayMode = (newMode == .anaglyph ? .colorAnaglyph : .sbs)
                session.updateStereoPreview()
            }

            // Horizontal Shift (px) 3点セット
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Horizontal Shift (px)")
                        .appSystemFont(size: 11.5, weight: .semibold)
                    Spacer()
                    ResetButton(isModified: abs(session.windowShiftX - session.autoOptimalShiftX) > 0.05) {
                        session.resetWindowShiftToAuto()
                    }
                    Button {
                        session.windowShiftX = max(-300.0, session.windowShiftX - 1.0)
                        session.updateStereoPreview()
                        session.autoSaveWindowSettings()
                    } label: {
                        Image(systemName: "minus")
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    NumericInput(
                        value: $session.windowShiftX,
                        range: -300.0...300.0,
                        format: "%.1f"
                    ) {
                        session.updateStereoPreview()
                        session.autoSaveWindowSettings()
                    }
                    Button {
                        session.windowShiftX = min(300.0, session.windowShiftX + 1.0)
                        session.updateStereoPreview()
                        session.autoSaveWindowSettings()
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                Slider(value: $session.windowShiftX, in: -300.0...300.0) { editing in
                    if editing {
                        session.pushCurrentSnapshot(actionName: String(localized: "Window Shift"))
                    } else {
                        session.updateStereoPreview()
                        session.autoSaveWindowSettings()
                    }
                }
                .tint(.brightAmber)
                .onChange(of: session.windowShiftX) { _, newShift in
                    guard !session.isLoadingCard, !session.isResettingState, !session.isPreparingEmbedding else { return }
                    session.isDirty = true
                    session.vm.windowShiftX = newShift
                    session.updateStereoPreview()
                }
            }

            // Swap L/R
            Toggle(isOn: Binding(
                get: { session.isSwapped },
                set: { newVal in
                    if newVal != session.isSwapped {
                        session.toggleSwapLeftRight()
                    }
                }
            )) {
                HStack(spacing: 4) {
                    Text("Swap Left / Right")
                        .appSystemFont(size: 11)
                    Text("X")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 4)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            // Invert Negative
            Toggle(isOn: Binding(
                get: { session.isNegativeInverted },
                set: { newVal in
                    if newVal != session.isNegativeInverted {
                        session.toggleNegativeInvert()
                    }
                }
            )) {
                HStack(spacing: 4) {
                    Text("Invert Negative")
                        .appSystemFont(size: 11)
                    Text("I")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 4)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            // StereoDepthBudgetMeterView
            StereoDepthBudgetMeterView(
                nearPercent: session.nearParallaxPercent,
                farPercent: session.farParallaxPercent,
                hasWindowViolation: session.hasWindowViolationRisk,
                isAvailable: true,
                compact: false,
                onAutoOptimize: abs(session.windowShiftX - session.autoOptimalShiftX) > 0.5 ? {
                    session.resetWindowShiftToAuto()
                } : nil
            )
            .padding(.top, 4)
        }
    }

    // MARK: - Bottom Footer Bar

    private var bottomWorkbenchFooter: some View {
        HStack(spacing: 12) {
            Toggle(isOn: $vm.autoExportTrainingDatasetOnMaskApply) {
                Text("Auto-export 3-class PNG")
                    .appSystemFont(size: 11)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)

            Button {
                chooseDatasetDirectory()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    Text(URL(fileURLWithPath: vm.trainingDatasetDirectoryPath).lastPathComponent)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if let banner = session.statusBanner {
                HStack(spacing: 4) {
                    Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundColor(banner.isError ? .orange : .green)
                    Text(banner.text)
                        .appSystemFont(size: 10.5)
                        .foregroundColor(banner.isError ? .orange : .secondary)
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .appSystemFont(size: 10)
                        .foregroundColor(.green.opacity(0.8))
                    Text("Auto-saved")
                        .appSystemFont(size: 10.5)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            Button {
                session.undoLastAction()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.backward")
                    Text("Undo")
                    Text("⌘Z")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 4)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut("z", modifiers: .command)
            .disabled(!session.canUndo)
            .help(session.undoActionName.map { "\(String(localized: "Undo")) \($0)" } ?? String(localized: "Undo"))

            Button {
                session.redoLastAction()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.uturn.forward")
                    Text("Redo")
                    Text("⇧⌘Z")
                        .appSystemFont(size: 9.5, weight: .semibold, design: .monospaced)
                        .padding(.horizontal, 4)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut("z", modifiers: [.command, .shift])
            .disabled(!session.canRedo)
            .help(session.redoActionName.map { "\(String(localized: "Redo")) \($0)" } ?? String(localized: "Redo"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.24))
    }

    // MARK: - Shortcuts (Space, V, G, D, Arrows)

    private var hiddenShortcutButtons: some View {
        Group {
            // Esc: 変更を破棄してメイン画面に戻る
            Button("Cancel Workbench") {
                session.cancelAndDiscardChanges()
                onClose()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // ⌘← / ⌘→: 前後の画像へ移動
            Button("Previous Image") {
                session.navigatePrevious()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            Button("Next Image") {
                session.navigateNext()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // Space: 常にカード側の Overlay ↔ White Cutout 切替
            Button("Toggle Mask Preview Style") {
                withAnimation(.easeInOut(duration: 0.12)) {
                    session.previewStyle = (session.previewStyle == .overlay) ? .whiteCutout : .overlay
                }
                session.updateStereoPreview()
            }
            .keyboardShortcut(.space, modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // V: 常にウィンドウ側の Anaglyph ↔ SBS 切替
            Button("Toggle Stereo Mode") {
                session.stereoPreviewMode = (session.stereoPreviewMode == .anaglyph) ? .sbs : .anaglyph
                session.vm.displayMode = (session.stereoPreviewMode == .anaglyph ? .colorAnaglyph : .sbs)
                session.updateStereoPreview()
            }
            .keyboardShortcut("v", modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // G: ガイド調整 ↔ SAM 点補正切替
            Button("Toggle Guides") {
                session.toolMode = (session.toolMode == .adjustGuides) ? .positivePoint : .adjustGuides
            }
            .keyboardShortcut("g", modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // D: ガイドから直接マスク生成 (トグル)
            Button("Toggle Direct Guide Mask") {
                session.toggleDirectGuideMask()
            }
            .keyboardShortcut("d", modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // X: 左右画像入れ替え
            Button("Toggle Swap Left / Right") {
                session.toggleSwapLeftRight()
            }
            .keyboardShortcut("x", modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // I: ネガポジ反転
            Button("Toggle Invert Negative") {
                session.toggleNegativeInvert()
            }
            .keyboardShortcut("i", modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            // Left / Right Arrow: windowShiftX 微調整
            Button("Shift Left") {
                session.adjustWindowShift(delta: -1.0)
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            Button("Shift Right") {
                session.adjustWindowShift(delta: 1.0)
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            Button("Shift Left Fast") {
                session.adjustWindowShift(delta: -5.0)
            }
            .keyboardShortcut(.leftArrow, modifiers: .shift)
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)

            Button("Shift Right Fast") {
                session.adjustWindowShift(delta: 5.0)
            }
            .keyboardShortcut(.rightArrow, modifiers: .shift)
            .frame(width: 0, height: 0).opacity(0).allowsHitTesting(false)
        }
    }

    // MARK: - Canvas Guide Overlay & Geometry Helpers

    private func guidesAndArchOverlayCanvas(size: CGSize) -> some View {
        let w = size.width
        let h = size.height
        let boxL = session.baseAnchorBoxL
        let boxR = session.baseAnchorBoxR
        let archParams = StereoCardSegmenter.makeGuideArchParams(
            topRyRatio: session.guideTopArchRatio,
            botRyRatio: session.guideBotRoundRatio
        )

        return Canvas { context, _ in
            let splitMidX = ((boxL.normMaxX + boxR.normMinX) * 0.5) * w
            let activeHandle = session.draggingGuide ?? hoveredGuide

            func drawGuide(from p0: CGPoint, to p1: CGPoint, color: Color, isActive: Bool = false) {
                var path = Path()
                path.move(to: p0)
                path.addLine(to: p1)
                context.stroke(path, with: .color(.black.opacity(0.6)), lineWidth: isActive ? 4.4 : 2.8)
                context.stroke(path, with: .color(isActive ? .yellow : color), lineWidth: isActive ? 2.4 : 1.4)
            }

            // 1. アーチ・角丸輪郭（内側インセット反映）
            let insetFrac = min(0.05, max(0.0, session.guideInsetRatio))
            for box in [boxL, boxR] {
                let rawRect = CGRect(
                    x: box.normMinX * w,
                    y: box.normMinY * h,
                    width: max(4, (box.normMaxX - box.normMinX) * w),
                    height: max(4, (box.normMaxY - box.normMinY) * h)
                )
                let rect = rawRect.insetBy(dx: rawRect.width * insetFrac, dy: rawRect.height * insetFrac)
                let archPath = makeArchContourPath(in: rect, params: archParams)
                context.stroke(archPath, with: .color(.black.opacity(0.9)), lineWidth: 2.2)
                context.stroke(archPath, with: .color(.white.opacity(0.95)), style: StrokeStyle(lineWidth: 1.4, dash: [6, 4]))

                // 1b. 水平シフト (windowShiftX) に連動した実効クロップ範囲
                let baseW = Double(max(1, vm.imageWidth))
                let shiftRatio = session.windowShiftX / baseW
                if abs(shiftRatio) > 0.005 {
                    let trimPx = min(rect.width * 0.45, rect.width * abs(shiftRatio))
                    let cropRect: CGRect
                    let trimRect: CGRect
                    if shiftRatio < 0 {
                        // 負シフト時は左枠の左端・右枠の右端方向が削られる
                        if box == boxL {
                            trimRect = CGRect(x: rect.minX, y: rect.minY, width: trimPx, height: rect.height)
                            cropRect = CGRect(x: rect.minX + trimPx, y: rect.minY, width: rect.width - trimPx, height: rect.height)
                        } else {
                            trimRect = CGRect(x: rect.maxX - trimPx, y: rect.minY, width: trimPx, height: rect.height)
                            cropRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width - trimPx, height: rect.height)
                        }
                    } else {
                        // 正シフト時は左枠の右端・右枠の左端方向が削られる
                        if box == boxL {
                            trimRect = CGRect(x: rect.maxX - trimPx, y: rect.minY, width: trimPx, height: rect.height)
                            cropRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width - trimPx, height: rect.height)
                        } else {
                            trimRect = CGRect(x: rect.minX, y: rect.minY, width: trimPx, height: rect.height)
                            cropRect = CGRect(x: rect.minX + trimPx, y: rect.minY, width: rect.width - trimPx, height: rect.height)
                        }
                    }
                    context.fill(Path(trimRect), with: .color(.black.opacity(0.38)))
                    context.stroke(
                        Path(cropRect),
                        with: .color(.brightAmber.opacity(0.85)),
                        style: StrokeStyle(lineWidth: 1.3, dash: [4, 3])
                    )
                }
            }

            // 2. 水平ガイド
            let yTL = boxL.normMinY * h
            let yTR = boxR.normMinY * h
            let isTopActive = {
                if case .top = activeHandle { return true }
                return false
            }()
            drawGuide(from: CGPoint(x: 0, y: yTL), to: CGPoint(x: splitMidX, y: yTL), color: .cyan, isActive: isTopActive)
            drawGuide(from: CGPoint(x: splitMidX, y: yTR), to: CGPoint(x: w, y: yTR), color: .green, isActive: isTopActive)

            let yBL = boxL.normMaxY * h
            let yBR = boxR.normMaxY * h
            let isBotActive = {
                if case .bottom = activeHandle { return true }
                return false
            }()
            drawGuide(from: CGPoint(x: 0, y: yBL), to: CGPoint(x: splitMidX, y: yBL), color: .cyan, isActive: isBotActive)
            drawGuide(from: CGPoint(x: splitMidX, y: yBR), to: CGPoint(x: w, y: yBR), color: .green, isActive: isBotActive)

            // 3. 垂直ガイド
            let xLO = boxL.normMinX * w
            let xLI = boxL.normMaxX * w
            let xRI = boxR.normMinX * w
            let xRO = boxR.normMaxX * w
            drawGuide(from: CGPoint(x: xLO, y: 0), to: CGPoint(x: xLO, y: h), color: .cyan, isActive: activeHandle == .leftOuter)
            drawGuide(from: CGPoint(x: xLI, y: 0), to: CGPoint(x: xLI, y: h), color: .cyan, isActive: activeHandle == .leftInner)
            drawGuide(from: CGPoint(x: xRI, y: 0), to: CGPoint(x: xRI, y: h), color: .green, isActive: activeHandle == .rightInner)
            drawGuide(from: CGPoint(x: xRO, y: 0), to: CGPoint(x: xRO, y: h), color: .green, isActive: activeHandle == .rightOuter)

            // 4. 中央垂直ガイド用の左右オフセットつまみ (近接時も独立して掴める)
            let tabY = min(max(20.0, yTL + 20.0), h * 0.25)
            let tabW: CGFloat = 15.0
            let tabH: CGFloat = 18.0
            let leftTabRect = CGRect(x: xLI - tabW, y: tabY - tabH * 0.5, width: tabW, height: tabH)
            let rightTabRect = CGRect(x: xRI, y: tabY - tabH * 0.5, width: tabW, height: tabH)

            let leftTabPath = RoundedRectangle(cornerRadius: 3).path(in: leftTabRect)
            context.fill(leftTabPath, with: .color((activeHandle == .leftInner ? Color.yellow : Color.cyan).opacity(0.92)))
            context.stroke(leftTabPath, with: .color(.black.opacity(0.75)), lineWidth: 1.0)
            var leftArrow = Path()
            leftArrow.move(to: CGPoint(x: leftTabRect.midX + 2.5, y: leftTabRect.midY - 3.5))
            leftArrow.addLine(to: CGPoint(x: leftTabRect.midX - 2.5, y: leftTabRect.midY))
            leftArrow.addLine(to: CGPoint(x: leftTabRect.midX + 2.5, y: leftTabRect.midY + 3.5))
            leftArrow.closeSubpath()
            context.fill(leftArrow, with: .color(.black.opacity(0.85)))

            let rightTabPath = RoundedRectangle(cornerRadius: 3).path(in: rightTabRect)
            context.fill(rightTabPath, with: .color((activeHandle == .rightInner ? Color.yellow : Color.green).opacity(0.92)))
            context.stroke(rightTabPath, with: .color(.black.opacity(0.75)), lineWidth: 1.0)
            var rightArrow = Path()
            rightArrow.move(to: CGPoint(x: rightTabRect.midX - 2.5, y: rightTabRect.midY - 3.5))
            rightArrow.addLine(to: CGPoint(x: rightTabRect.midX + 2.5, y: rightTabRect.midY))
            rightArrow.addLine(to: CGPoint(x: rightTabRect.midX - 2.5, y: rightTabRect.midY + 3.5))
            rightArrow.closeSubpath()
            context.fill(rightArrow, with: .color(.black.opacity(0.85)))
        }
        .frame(width: w, height: h)
    }

    private func makeArchContourPath(in rect: CGRect, params: StereoCardSegmenter.ArchShapeParams) -> Path {
        let x0 = rect.minX, x1 = rect.maxX, y0 = rect.minY, y1 = rect.maxY
        let w = rect.width, h = rect.height
        let hasTop = (params.topRxRatio > 0.005 && params.topRyRatio > 0.005)
        let hasBot = (params.botRxRatio > 0.005 && params.botRyRatio > 0.005)
        let isFullArch = hasTop && params.topRxRatio >= 0.48

        let rxTop = hasTop ? min(w * 0.5, w * params.topRxRatio) : 0.0
        let ryTop = hasTop ? min(h * 0.5, h * params.topRyRatio) : 0.0
        let rxBot = hasBot ? min(w * 0.45, w * params.botRxRatio) : 0.0
        let ryBot = hasBot ? min(h * 0.45, h * params.botRyRatio) : 0.0

        var p = Path()
        let steps = 28

        if isFullArch {
            p.move(to: CGPoint(x: x0, y: y0 + ryTop))
            for i in 0...steps {
                let t = Double(i) / Double(steps)
                let a = (t * 2.0) - 1.0
                let px = x0 + t * w
                let py = y0 + ryTop * (1.0 - sqrt(max(0.0, 1.0 - a * a)))
                p.addLine(to: CGPoint(x: px, y: py))
            }
        } else if hasTop {
            p.move(to: CGPoint(x: x0, y: y0 + ryTop))
            for i in 0...14 {
                let theta = Double.pi * (1.0 - Double(i) / 14.0 * 0.5)
                let px = (x0 + rxTop) + rxTop * cos(theta)
                let py = (y0 + ryTop) - ryTop * sin(theta)
                p.addLine(to: CGPoint(x: px, y: py))
            }
            p.addLine(to: CGPoint(x: x1 - rxTop, y: y0))
            for i in 0...14 {
                let theta = Double.pi * 0.5 * (1.0 - Double(i) / 14.0)
                let px = (x1 - rxTop) + rxTop * cos(theta)
                let py = (y0 + ryTop) - ryTop * sin(theta)
                p.addLine(to: CGPoint(x: px, y: py))
            }
        } else {
            p.move(to: CGPoint(x: x0, y: y0))
            p.addLine(to: CGPoint(x: x1, y: y0))
        }

        if hasBot {
            p.addLine(to: CGPoint(x: x1, y: y1 - ryBot))
            for i in 0...14 {
                let theta = Double.pi * 0.5 * (Double(i) / 14.0)
                let px = (x1 - rxBot) + rxBot * cos(theta)
                let py = (y1 - ryBot) + ryBot * sin(theta)
                p.addLine(to: CGPoint(x: px, y: py))
            }
            p.addLine(to: CGPoint(x: x0 + rxBot, y: y1))
            for i in 0...14 {
                let theta = Double.pi * (0.5 + 0.5 * Double(i) / 14.0)
                let px = (x0 + rxBot) + rxBot * cos(theta)
                let py = (y1 - ryBot) + ryBot * sin(theta)
                p.addLine(to: CGPoint(x: px, y: py))
            }
            let topJoinY = (isFullArch || hasTop) ? (y0 + ryTop) : y0
            p.addLine(to: CGPoint(x: x0, y: topJoinY))
        } else {
            p.addLine(to: CGPoint(x: x1, y: y1))
            p.addLine(to: CGPoint(x: x0, y: y1))
            let topJoinY = (isFullArch || hasTop) ? (y0 + ryTop) : y0
            p.addLine(to: CGPoint(x: x0, y: topJoinY))
        }
        p.closeSubpath()
        return p
    }

    private func samPointsOverlayCanvas(size: CGSize) -> some View {
        let w = size.width, h = size.height
        return ZStack(alignment: .topLeading) {
            ForEach(session.points) { pt in
                Image(systemName: pt.isPositive ? "plus.circle.fill" : "minus.circle.fill")
                    .foregroundColor(pt.isPositive ? .green : .red)
                    .background(Color.black.opacity(0.6), in: Circle())
                    .appSystemFont(size: 13, weight: .bold)
                    .position(x: pt.normX * w, y: pt.normY * h)
            }
        }
        .frame(width: w, height: h)
    }

    private func handleCanvasClick(at pt: CGPoint, in size: CGSize) {
        let w = max(1.0, size.width)
        let h = max(1.0, size.height)
        let nx = Double(pt.x / w)
        let ny = Double(pt.y / h)
        let splitMidX = ((session.baseAnchorBoxL.normMaxX + session.baseAnchorBoxR.normMinX) * 0.5) * w
        let side: CardPrintSide = (pt.x <= splitMidX) ? .left : .right

        let flags = NSEvent.modifierFlags
        if flags.contains(.shift) {
            session.removeNearestPoint(normX: nx, normY: ny)
            return
        }

        let isPositive = (session.toolMode == .positivePoint)
        session.addPromptPoint(normX: nx, normY: ny, isPositive: isPositive, side: side)
    }

    private func handleGuideDragChanged(value: DragGesture.Value, in size: CGSize) {
        let w = max(1.0, size.width)
        let h = max(1.0, size.height)
        let nx = min(1.0, max(0.0, Double(value.location.x / w)))
        let ny = min(1.0, max(0.0, Double(value.location.y / h)))

        if session.draggingGuide == nil {
            session.draggingGuide = hitTestGuide(at: value.startLocation, size: size)
            session.pendingDragSnapshot = session.captureSnapshot()
        }

        guard let handle = session.draggingGuide else { return }
        let minW = 0.05, minH = 0.08
        let useWidthLock = session.lockEqualGuideWidth

        switch handle {
        case .top:
            let maxTop = min(session.baseAnchorBoxL.normMaxY, session.baseAnchorBoxR.normMaxY) - minH
            let clamped = min(max(0.0, maxTop), ny)
            session.baseAnchorBoxL.normMinY = clamped
            session.baseAnchorBoxR.normMinY = clamped
        case .bottom:
            let minBot = max(session.baseAnchorBoxL.normMinY, session.baseAnchorBoxR.normMinY) + minH
            let clamped = max(min(1.0, minBot), ny)
            session.baseAnchorBoxL.normMaxY = clamped
            session.baseAnchorBoxR.normMaxY = clamped
        case .leftOuter:
            if useWidthLock {
                let maxAllowedW = max(minW, min(session.baseAnchorBoxL.normMaxX, 1.0 - session.baseAnchorBoxR.normMinX))
                let clampedW = min(maxAllowedW, max(minW, session.baseAnchorBoxL.normMaxX - nx))
                session.baseAnchorBoxL.normMinX = session.baseAnchorBoxL.normMaxX - clampedW
                session.baseAnchorBoxR.normMaxX = session.baseAnchorBoxR.normMinX + clampedW
            } else {
                session.baseAnchorBoxL.normMinX = min(session.baseAnchorBoxL.normMaxX - minW, nx)
            }
        case .leftInner:
            let lo = session.baseAnchorBoxL.normMinX + minW
            let hi = session.baseAnchorBoxR.normMinX
            let newLeftMaxX = min(hi, max(lo, nx))
            session.baseAnchorBoxL.normMaxX = newLeftMaxX
            if useWidthLock {
                let targetW = newLeftMaxX - session.baseAnchorBoxL.normMinX
                let clampedW = min(targetW, 1.0 - session.baseAnchorBoxR.normMinX)
                session.baseAnchorBoxL.normMaxX = session.baseAnchorBoxL.normMinX + clampedW
                session.baseAnchorBoxR.normMaxX = session.baseAnchorBoxR.normMinX + clampedW
            }
        case .rightInner:
            let lo = session.baseAnchorBoxL.normMaxX
            let hi = session.baseAnchorBoxR.normMaxX - minW
            let newRightMinX = min(hi, max(lo, nx))
            session.baseAnchorBoxR.normMinX = newRightMinX
            if useWidthLock {
                let targetW = session.baseAnchorBoxR.normMaxX - newRightMinX
                let clampedW = min(targetW, session.baseAnchorBoxL.normMaxX)
                session.baseAnchorBoxR.normMinX = session.baseAnchorBoxR.normMaxX - clampedW
                session.baseAnchorBoxL.normMinX = session.baseAnchorBoxL.normMaxX - clampedW
            }
        case .rightOuter:
            if useWidthLock {
                let maxAllowedW = max(minW, min(session.baseAnchorBoxL.normMaxX, 1.0 - session.baseAnchorBoxR.normMinX))
                let clampedW = min(maxAllowedW, max(minW, nx - session.baseAnchorBoxR.normMinX))
                session.baseAnchorBoxR.normMaxX = session.baseAnchorBoxR.normMinX + clampedW
                session.baseAnchorBoxL.normMinX = session.baseAnchorBoxL.normMaxX - clampedW
            } else {
                session.baseAnchorBoxR.normMaxX = max(session.baseAnchorBoxR.normMinX + minW, nx)
            }
        }
        session.effectiveBoxL = session.baseAnchorBoxL
        session.effectiveBoxR = session.baseAnchorBoxR
    }

    private func handleGuideDragEnded(in size: CGSize, endLocation: CGPoint) {
        session.draggingGuide = nil
        if let snap = session.pendingDragSnapshot {
            if snap.baseAnchorBoxL != session.baseAnchorBoxL || snap.baseAnchorBoxR != session.baseAnchorBoxR {
                session.pushSnapshot(snap)
                session.isDirty = true
                if session.isDirectGuideMaskActive {
                    session.commitGuideMaskChange()
                } else {
                    session.rerunBothSidesInference()
                }
            }
            session.pendingDragSnapshot = nil
        }
    }

    private func hitTestGuide(at pt: CGPoint, size: CGSize) -> WorkbenchGuideHandle? {
        let w = size.width, h = size.height
        let tol: CGFloat = 14.0
        let boxL = session.baseAnchorBoxL
        let boxR = session.baseAnchorBoxR

        let yTopL = boxL.normMinY * h
        let yBotL = boxL.normMaxY * h
        let xLO = boxL.normMinX * w
        let xLI = boxL.normMaxX * w
        let xRI = boxR.normMinX * w
        let xRO = boxR.normMaxX * w

        // 1. オフセットつまみ領域の優先判定（近接時・完全一致時でも左右を確実に選択）
        let tabY = min(max(20.0, yTopL + 20.0), h * 0.25)
        if abs(pt.y - tabY) <= 14.0 {
            if pt.x >= xLI - 20.0 && pt.x <= xLI { return .leftInner }
            if pt.x >= xRI && pt.x <= xRI + 20.0 { return .rightInner }
        }

        // 2. 全ガイドラインの距離を比較し、最も近いものを選択
        let midInnerX = (xLI + xRI) * 0.5
        let candidates: [(WorkbenchGuideHandle, CGFloat)] = [
            (.leftOuter, abs(pt.x - xLO)),
            (.leftInner, abs(pt.x - xLI)),
            (.rightInner, abs(pt.x - xRI)),
            (.rightOuter, abs(pt.x - xRO)),
            (.top(side: .left), abs(pt.y - yTopL)),
            (.bottom(side: .left), abs(pt.y - yBotL))
        ]
        guard let best = candidates.min(by: { $0.1 < $1.1 }), best.1 < tol else {
            return nil
        }

        // 3. 中央2本が近接している場合は中点より左＝青(leftInner)、右＝緑(rightInner)を保証
        if best.0 == .leftInner || best.0 == .rightInner {
            if abs(xRI - xLI) < tol * 2.0 {
                return (pt.x <= midInnerX) ? .leftInner : .rightInner
            }
        }
        return best.0
    }

    private func fitRect(contentSize: CGSize, in bounds: CGSize, padding: CGFloat) -> CGRect {
        let availW = max(1, bounds.width - padding * 2)
        let availH = max(1, bounds.height - padding * 2)
        let scale = min(availW / max(1, contentSize.width), availH / max(1, contentSize.height))
        let drawW = contentSize.width * scale
        let drawH = contentSize.height * scale
        let x = (bounds.width - drawW) * 0.5
        let y = (bounds.height - drawH) * 0.5
        return CGRect(x: x, y: y, width: drawW, height: drawH)
    }

    private func chooseDatasetDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: vm.trainingDatasetDirectoryPath, isDirectory: true)
        panel.prompt = String(localized: "Select")
        if panel.runModal() == .OK, let url = panel.url {
            vm.trainingDatasetDirectoryPath = url.path
        }
    }
}
