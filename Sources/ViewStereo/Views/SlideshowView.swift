import AppKit
import StereoStudioCore
import SwiftUI

// MARK: - 全画面スライドショービュー（自動隠蔽 HUD 付き）

struct SlideshowView: View {
    @ObservedObject var controller: SlideshowController
    @State private var isHUDVisible: Bool = true
    @State private var isHoveringHUD: Bool = false
    @State private var hudHideWorkItem: DispatchWorkItem? = nil

    private var isJapanese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // メイン画像キャンバス
            if let img = controller.currentImage {
                slideImageView(img)
                    .opacity(controller.transitionOpacity)
            } else if controller.isLoadingCurrentSlide {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.brightBlue)
                    .scaleEffect(1.2)
            }

            // 読み込み中インジケータ（画像表示中の切り替え待機）
            if controller.isLoadingCurrentSlide && controller.currentImage != nil && !controller.isExternalDisplayMode {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.brightBlue)
                        Text(isJapanese ? "読み込み中..." : "Loading...")
                            .appSystemFont(size: 11.5, weight: .semibold)
                            .foregroundColor(.white.opacity(0.9))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .padding(.bottom, 128)
                }
                .allowsHitTesting(false)
            }

            // 外部モニター投影時はクリーン全画面を維持し HUD を出さない
            if !controller.isExternalDisplayMode {
                // 最下部 2px 進行バー（HUD 表示中のみ表示して暗室鑑賞を邪魔しない）
                if controller.isPlaying && controller.intervalSeconds > 0 && controller.slides.count > 1 {
                    VStack {
                        Spacer()
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(Color.white.opacity(0.08))
                                Rectangle()
                                    .fill(Color.brightBlue)
                                    .frame(width: max(0, geo.size.width * min(1.0, max(0.0, controller.progress))))
                            }
                        }
                        .frame(height: 2.5)
                    }
                    .opacity(isHUDVisible ? 0.95 : 0.0)
                    .animation(.easeInOut(duration: 0.25), value: isHUDVisible)
                    .allowsHitTesting(false)
                }

                // 上部 HUD + 下部 2段カプセル HUD
                VStack(spacing: 0) {
                    topHUDBar
                    Spacer()
                    bottomHUDDock
                        .onHover { hovering in
                            isHoveringHUD = hovering
                            if hovering {
                                cancelScheduledHUDHide()
                            } else {
                                scheduleHUDHide()
                            }
                        }
                }
                .opacity(isHUDVisible ? 1.0 : 0.0)
                .allowsHitTesting(isHUDVisible)
                .animation(.easeInOut(duration: 0.25), value: isHUDVisible)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard !controller.isExternalDisplayMode else { return }
            switch phase {
            case .active:
                revealHUDAndResetTimer()
            case .ended:
                break
            }
        }
        .onTapGesture {
            guard !controller.isExternalDisplayMode else { return }
            if isHUDVisible {
                controller.togglePlayPause()
            } else {
                revealHUDAndResetTimer()
            }
        }
        .onAppear {
            if !controller.isExternalDisplayMode {
                revealHUDAndResetTimer()
            }
        }
        .onDisappear {
            cancelScheduledHUDHide()
            NSCursor.unhide()
        }
    }

    @ViewBuilder
    private func slideImageView(_ img: NSImage) -> some View {
        if controller.displayMode == .polarized {
            // 物理ピクセル 1:1 補間なし描画（クロストーク防止）
            Image(nsImage: img)
                .interpolation(.none)
                .antialiased(false)
                .frame(width: img.size.width, height: img.size.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if controller.displayMode == .sbs && controller.sbsLayout != .standard {
            Image(nsImage: img)
                .interpolation(.high)
                .antialiased(true)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Image(nsImage: img)
                .interpolation(.high)
                .antialiased(true)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(12)
        }
    }

    // MARK: - Top HUD

    private var topHUDBar: some View {
        HStack(spacing: 12) {
            if controller.showOverlayInfo, let slide = controller.currentSlide {
                HStack(spacing: 8) {
                    Text(String(format: "%02d / %02d", controller.currentIndex + 1, max(1, controller.slides.count)))
                        .appSystemFont(size: 11.5, weight: .bold, design: .monospaced)
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 1))

                    Text(slide.displayName)
                        .appSystemFont(size: 12.5, weight: .semibold)
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if controller.isSwappedOverride && controller.displayMode != .twoD {
                        Text(LocalizedStringKey("Swapped (R⇄L)"))
                            .appSystemFont(size: 11, weight: .bold)
                            .foregroundColor(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.brightAmber))
                    }

                    if controller.displayMode == .polarized && controller.isHiDPIScaledWarning {
                        Text(isJapanese ? "1:1 偏光（ネイティブ解像度推奨）" : "1:1 Polarized (Native Resolution Recommended)")
                            .appSystemFont(size: 10.5, weight: .semibold)
                            .foregroundColor(.brightAmber)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.brightAmber.opacity(0.18)))
                            .overlay(Capsule().stroke(Color.brightAmber.opacity(0.45), lineWidth: 1))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.brightTeal)
                        .frame(width: 7, height: 7)
                    Text(controller.activeScreenName)
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.brightTeal)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.brightTeal.opacity(0.16)))
                .overlay(Capsule().stroke(Color.brightTeal.opacity(0.45), lineWidth: 1))

                Button {
                    controller.stop(syncMainSelection: true)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .bold))
                        Text(isJapanese ? "終了 (Esc)" : "Exit (Esc)")
                            .appSystemFont(size: 11.5, weight: .semibold)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.76), Color.black.opacity(0.0)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    // MARK: - Bottom 2-Tier Capsule HUD

    private var bottomHUDDock: some View {
        VStack(spacing: 8) {
            // 上段：立体視方式クイック切替（ライブラリー元画像モード時は非表示）
            if !controller.isLibraryOriginalMode {
                HStack(spacing: 4) {
                    ForEach(StereoDisplayMode.allCases) { mode in
                        let selected = controller.displayMode == mode
                        Button {
                            controller.setDisplayMode(mode)
                        } label: {
                            Text(mode.label)
                                .appSystemFont(size: 11, weight: selected ? .bold : .medium)
                                .foregroundColor(selected ? .brightBlue : .white.opacity(0.75))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule().fill(selected ? Color.brightBlue.opacity(0.24) : Color.clear)
                                )
                                .overlay(
                                    Capsule().stroke(selected ? Color.brightBlue.opacity(0.55) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    if controller.displayMode == .sbs {
                        Divider()
                            .frame(height: 16)
                            .overlay(Color.white.opacity(0.2))
                            .padding(.horizontal, 4)

                        Menu {
                            ForEach(SlideshowSBSLayout.allCases) { layout in
                                Button {
                                    controller.setSBSLayout(layout)
                                } label: {
                                    if controller.sbsLayout == layout {
                                        Label(LocalizedStringKey(layout.labelKey), systemImage: "checkmark")
                                    } else {
                                        Text(LocalizedStringKey(layout.labelKey))
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(LocalizedStringKey(controller.sbsLayout.labelKey))
                                    .appSystemFont(size: 11, weight: .semibold)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .foregroundColor(.brightTeal)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.brightTeal.opacity(0.16)))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }

                    Divider()
                        .frame(height: 16)
                        .overlay(Color.white.opacity(0.2))
                        .padding(.horizontal, 4)

                    Button {
                        controller.toggleSwapOverride()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.left.arrow.right")
                                .font(.system(size: 10, weight: .bold))
                            Text(isJapanese ? "スワップ (X)" : "Swap (X)")
                                .appSystemFont(size: 11, weight: .semibold)
                        }
                        .foregroundColor(controller.isSwappedOverride ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(controller.isSwappedOverride ? Color.brightAmber : Color.white.opacity(0.08))
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.86))
                        .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 1))
                        .shadow(color: Color.black.opacity(0.55), radius: 14, y: 6)
                )
            }

            // 下段：再生コントロール・間隔・ループ/シャッフル・出力先切替
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Button {
                        controller.previousSlide()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.slides.count <= 1)

                    Button {
                        controller.togglePlayPause()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                            Text(controller.isPlaying
                                ? (isJapanese ? "一時停止" : "Pause")
                                : (isJapanese ? "再生" : "Play"))
                                .appSystemFont(size: 12, weight: .bold)
                        }
                        .foregroundColor(Color(red: 0.02, green: 0.08, blue: 0.12))
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background(Capsule().fill(controller.isPlaying ? Color.brightBlue : Color.brightTeal))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.slides.count <= 1)

                    Button {
                        controller.nextSlide(manual: true)
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.slides.count <= 1)
                }

                Divider()
                    .frame(height: 18)
                    .overlay(Color.white.opacity(0.18))

                // 間隔メニュー
                Menu {
                    ForEach([3.0, 5.0, 8.0, 12.0, 20.0, 0.0], id: \.self) { sec in
                        Button {
                            controller.setIntervalSeconds(sec)
                        } label: {
                            let label = sec == 0
                                ? (isJapanese ? "手動送り" : "Manual")
                                : (isJapanese ? "\(Int(sec)) 秒" : "\(Int(sec))s")
                            if abs(controller.intervalSeconds - sec) < 0.01 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "timer")
                            .font(.system(size: 11))
                        Text(controller.intervalSeconds <= 0
                            ? (isJapanese ? "手動" : "Manual")
                            : (isJapanese ? "\(Int(controller.intervalSeconds))秒" : "\(Int(controller.intervalSeconds))s"))
                            .appSystemFont(size: 11.5, weight: .semibold, design: .monospaced)
                    }
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.1)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                // トランジションメニュー
                Menu {
                    ForEach(SlideshowTransition.allCases) { tr in
                        Button {
                            controller.setTransition(tr)
                        } label: {
                            if controller.transition == tr {
                                Label(LocalizedStringKey(tr.labelKey), systemImage: "checkmark")
                            } else {
                                Text(LocalizedStringKey(tr.labelKey))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 11))
                        Text(LocalizedStringKey(controller.transition.labelKey))
                            .appSystemFont(size: 11, weight: .medium)
                    }
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.1)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                hudToggleChip(
                    icon: "repeat",
                    title: isJapanese ? "ループ" : "Loop",
                    isOn: controller.isLooping
                ) {
                    controller.toggleLooping()
                }

                hudToggleChip(
                    icon: "shuffle",
                    title: isJapanese ? "シャッフル" : "Shuffle",
                    isOn: controller.isShuffled
                ) {
                    controller.toggleShuffle()
                }

                hudToggleChip(
                    icon: "info.circle",
                    title: isJapanese ? "情報" : "Info",
                    isOn: controller.showOverlayInfo
                ) {
                    controller.toggleOverlayInfo()
                }

                if controller.availableTargets.count > 1 {
                    Menu {
                        ForEach(controller.availableTargets) { target in
                            Button {
                                controller.switchTargetDisplay(to: target)
                            } label: {
                                let label = target.resolutionLabel.map { "\(target.displayName) (\($0))" } ?? target.displayName
                                if controller.targetDisplay == target {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "display")
                                .font(.system(size: 11))
                            Text(isJapanese ? "画面切替" : "Display")
                                .appSystemFont(size: 11, weight: .semibold)
                        }
                        .foregroundColor(.brightTeal)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.brightTeal.opacity(0.16)))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.88))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.15), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.6), radius: 18, y: 8)
            )
        }
        .padding(.bottom, 22)
        .padding(.horizontal, 16)
    }

    private func hudToggleChip(icon: String, title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .appSystemFont(size: 11, weight: isOn ? .bold : .medium)
            }
            .foregroundColor(isOn ? .brightBlue : .white.opacity(0.68))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isOn ? Color.brightBlue.opacity(0.22) : Color.white.opacity(0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isOn ? Color.brightBlue.opacity(0.45) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Auto-Hide Timer

    private func revealHUDAndResetTimer() {
        NSCursor.unhide()
        if !isHUDVisible {
            isHUDVisible = true
        }
        if !isHoveringHUD {
            scheduleHUDHide()
        }
    }

    private func scheduleHUDHide() {
        cancelScheduledHUDHide()
        let item = DispatchWorkItem {
            guard !isHoveringHUD, !controller.isExternalDisplayMode else { return }
            isHUDVisible = false
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hudHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    private func cancelScheduledHUDHide() {
        hudHideWorkItem?.cancel()
        hudHideWorkItem = nil
    }
}

// MARK: - 起動設定ポップオーバー（ツールバー ▾ ボタンから表示）

struct SlideshowLauncherPopover: View {
    @ObservedObject var vm: ViewStereoViewModel
    @ObservedObject var controller: SlideshowController
    let onStart: (SlideshowScope, SlideshowTargetDisplay, StereoDisplayMode?) -> Void

    @State private var selectedScope: SlideshowScope = .allInWorkspace
    @State private var selectedTarget: SlideshowTargetDisplay = .currentScreen
    @State private var useCustomDisplayMode: Bool = false
    @State private var customDisplayMode: StereoDisplayMode = .stereoviewCard

    private var isJapanese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
    }

    var body: some View {
        let allCount = vm.browserStore.allVisibleItems().filter { !$0.isVideo }.count
        let selCount = vm.browserStore.resolveBatchItems().filter { !$0.isVideo }.count
        let hasSelection = !vm.browserStore.selectedNodeIDs.isEmpty && selCount > 0

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "play.rectangle.fill")
                        .foregroundColor(.brightBlue)
                    Text(LocalizedStringKey("Slideshow Settings"))
                        .appSystemFont(size: 13, weight: .bold)
                }
                Spacer()
                Text("⌥⌘P")
                    .appSystemFont(size: 11, weight: .medium, design: .monospaced)
                    .foregroundColor(.secondary)
            }

            Divider().opacity(0.35)

            // 出力先ディスプレイ
            VStack(alignment: .leading, spacing: 6) {
                Text(LocalizedStringKey("Target Display"))
                    .appSystemFont(size: 11, weight: .semibold)
                    .foregroundColor(.secondary)

                ForEach(controller.availableTargets) { target in
                    let isSelected = selectedTarget == target
                    Button {
                        selectedTarget = target
                    } label: {
                        HStack {
                            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                .foregroundColor(isSelected ? .brightBlue : .secondary)
                                .font(.system(size: 12))
                            Text(target.displayName)
                                .appSystemFont(size: 11.5, weight: isSelected ? .bold : .medium)
                                .foregroundColor(.primary)
                                .lineLimit(1)
                            Spacer()
                            if let res = target.resolutionLabel {
                                Text(res)
                                    .appSystemFont(size: 10.5, design: .monospaced)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isSelected ? Color.brightBlue.opacity(0.15) : Color.white.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.brightBlue.opacity(0.5) : Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // 再生対象 & 立体視方式
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("Scope"))
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.secondary)
                    Picker("", selection: $selectedScope) {
                        Text(isJapanese ? "フォルダ全体 (\(max(allCount, vm.hasLoadedImages ? 1 : 0)))" : "All (\(max(allCount, vm.hasLoadedImages ? 1 : 0)))")
                            .tag(SlideshowScope.allInWorkspace)
                        if hasSelection {
                            Text(isJapanese ? "選択中のみ (\(selCount))" : "Selected (\(selCount))")
                                .tag(SlideshowScope.selectedOnly)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("Interval"))
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { controller.intervalSeconds },
                        set: { controller.setIntervalSeconds($0) }
                    )) {
                        Text(isJapanese ? "3 秒" : "3s").tag(3.0)
                        Text(isJapanese ? "5 秒" : "5s").tag(5.0)
                        Text(isJapanese ? "8 秒" : "8s").tag(8.0)
                        Text(isJapanese ? "12 秒" : "12s").tag(12.0)
                        Text(isJapanese ? "20 秒" : "20s").tag(20.0)
                        Text(isJapanese ? "手動送り" : "Manual").tag(0.0)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            // 立体視方式 & トランジション
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("Display Mode"))
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { useCustomDisplayMode ? customDisplayMode.rawValue : -1 },
                        set: { val in
                            if val == -1 {
                                useCustomDisplayMode = false
                            } else if let m = StereoDisplayMode(rawValue: val) {
                                useCustomDisplayMode = true
                                customDisplayMode = m
                            }
                        }
                    )) {
                        Text(isJapanese ? "現在モードに合わせる" : "Match Current").tag(-1)
                        Divider()
                        ForEach(StereoDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("Transition"))
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { controller.transition },
                        set: { controller.setTransition($0) }
                    )) {
                        ForEach(SlideshowTransition.allCases) { tr in
                            Text(LocalizedStringKey(tr.labelKey)).tag(tr)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if (useCustomDisplayMode && customDisplayMode == .sbs) || (!useCustomDisplayMode && vm.displayMode == .sbs) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LocalizedStringKey("SBS Fit Mode"))
                        .appSystemFont(size: 11, weight: .semibold)
                        .foregroundColor(.secondary)
                    Picker("", selection: Binding(
                        get: { controller.sbsLayout },
                        set: { controller.setSBSLayout($0) }
                    )) {
                        ForEach(SlideshowSBSLayout.allCases) { l in
                            Text(LocalizedStringKey(l.labelKey)).tag(l)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }

            // チェックボックス
            HStack(spacing: 14) {
                Toggle(isJapanese ? "ループ" : "Loop", isOn: Binding(
                    get: { controller.isLooping },
                    set: { _ in controller.toggleLooping() }
                ))
                Toggle(isJapanese ? "シャッフル" : "Shuffle", isOn: Binding(
                    get: { controller.isShuffled },
                    set: { _ in controller.toggleShuffle() }
                ))
                Toggle(isJapanese ? "情報表示" : "Info", isOn: Binding(
                    get: { controller.showOverlayInfo },
                    set: { _ in controller.toggleOverlayInfo() }
                ))
            }
            .toggleStyle(.checkbox)
            .appSystemFont(size: 11.5)

            Button {
                onStart(
                    selectedScope,
                    selectedTarget,
                    useCustomDisplayMode ? customDisplayMode : nil
                )
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                    Text(LocalizedStringKey("Start Slideshow"))
                        .appSystemFont(size: 12, weight: .bold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.brightBlue)
            .disabled(!vm.canStartSlideshow)
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            controller.refreshAvailableTargets()
            selectedTarget = controller.targetDisplay
            customDisplayMode = vm.displayMode
            let selCount = vm.browserStore.selectedNodeIDs.count
            selectedScope = selCount > 1 ? .selectedOnly : .allInWorkspace
        }
    }
}

// MARK: - 外部モニター投影中のメイン画面上部コントロールバー

struct ExternalSlideshowStatusBar: View {
    @ObservedObject var controller: SlideshowController

    private var isJapanese: Bool {
        Locale.preferredLanguages.first?.hasPrefix("ja") ?? true
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Circle()
                    .fill(Color.brightTeal)
                    .frame(width: 8, height: 8)
                Image(systemName: "display")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(.brightTeal)
                Text(isJapanese
                    ? "外部モニターへ投影中: \(controller.activeScreenName)"
                    : "Projecting to External Display: \(controller.activeScreenName)")
                    .appSystemFont(size: 11.5, weight: .bold)
                    .foregroundColor(.white)
                    .lineLimit(1)

                Text(String(format: "%02d / %02d", controller.currentIndex + 1, max(1, controller.slides.count)))
                    .appSystemFont(size: 11, weight: .bold, design: .monospaced)
                    .foregroundColor(.white.opacity(0.85))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.12)))

                if let name = controller.currentSlide?.displayName {
                    Text(name)
                        .appSystemFont(size: 11)
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            // 外部出力専用の立体視モード切替
            if !controller.isLibraryOriginalMode {
                Picker("", selection: Binding(
                    get: { controller.displayMode },
                    set: { controller.setDisplayMode($0) }
                )) {
                    ForEach(StereoDisplayMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 135)
                .controlSize(.small)

                Button {
                    controller.toggleSwapOverride()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .buttonStyle(.bordered)
                .tint(controller.isSwappedOverride ? .brightAmber : .secondary)
                .controlSize(.small)
                .customTooltip(String(localized: "Swap Left / Right"))
            }

            HStack(spacing: 4) {
                Button {
                    controller.previousSlide()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.borderedProminent)
                .tint(controller.isPlaying ? .brightBlue : .brightTeal)
                .controlSize(.small)

                Button {
                    controller.nextSlide(manual: true)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                controller.stop(syncMainSelection: true)
            } label: {
                Text(isJapanese ? "投影を終了" : "Stop")
                    .appSystemFont(size: 11, weight: .bold)
            }
            .buttonStyle(.borderedProminent)
            .tint(.palestineRed)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(
            LinearGradient(
                colors: [
                    Color.palestineGreen.opacity(0.45),
                    Color.darkBlue.opacity(0.35)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .overlay(Divider().background(Color.brightTeal.opacity(0.45)), alignment: .bottom)
    }
}
