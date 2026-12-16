import AppKit
import SwiftUI

/// ボーダーレス全画面でもキー入力を受け取れる専用 NSWindow
final class SlideshowFullscreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// ボーダーレス全画面 NSWindow の生成・ターゲット NSScreen 配置・キーイベント制御を担うコントローラ
@MainActor
final class SlideshowWindowController: NSObject, NSWindowDelegate {
    private let controller: SlideshowController
    private var window: SlideshowFullscreenWindow?
    private var isExternal: Bool
    private var keyMonitor: Any?
    private var savedPresentationOptions: NSApplication.PresentationOptions?

    var onWindowClosed: (() -> Void)?

    init(controller: SlideshowController, screen: NSScreen, isExternal: Bool) {
        self.controller = controller
        self.isExternal = isExternal
        super.init()
        buildWindow(on: screen, isExternal: isExternal)
    }

    private func buildWindow(on screen: NSScreen, isExternal: Bool) {
        let win = SlideshowFullscreenWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = false
        win.isReleasedWhenClosed = false
        win.isMovable = false
        win.ignoresMouseEvents = false
        win.delegate = self

        applyWindowLevelAndBehavior(to: win, on: screen, isExternal: isExternal)

        let rootView = SlideshowView(controller: controller)
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: screen.frame.size)
        hosting.autoresizingMask = [.width, .height]
        win.contentView = hosting
        window = win
    }

    private func applyWindowLevelAndBehavior(to win: NSWindow, on screen: NSScreen, isExternal: Bool) {
        if isExternal {
            // 外部モニター投影時：メイン画面の作業を邪魔しないよう Space 全画面補助＆ステータスバー直上
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        } else {
            // 同一モニター全画面時：メニューバー・Dock を完全に覆う暗室表示
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
            win.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        }
        win.setFrame(screen.frame, display: true)
    }

    func present() {
        guard let win = window else { return }
        if !isExternal {
            savedPresentationOptions = NSApp.presentationOptions
            NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            win.orderFront(nil)
        }
        installKeyMonitor()
    }

    func moveToScreen(_ screen: NSScreen, isExternal: Bool) {
        self.isExternal = isExternal
        guard let win = window else { return }
        if isExternal {
            restorePresentationOptionsIfNeeded()
        } else if savedPresentationOptions == nil {
            savedPresentationOptions = NSApp.presentationOptions
            NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        }
        applyWindowLevelAndBehavior(to: win, on: screen, isExternal: isExternal)
        if isExternal {
            win.orderFront(nil)
        } else {
            win.makeKeyAndOrderFront(nil)
        }
    }

    func dismiss() {
        removeKeyMonitor()
        restorePresentationOptionsIfNeeded()
        NSCursor.unhide()
        if let win = window {
            win.delegate = nil
            win.orderOut(nil)
            win.close()
            window = nil
        }
    }

    private func restorePresentationOptionsIfNeeded() {
        if let saved = savedPresentationOptions {
            NSApp.presentationOptions = saved
            savedPresentationOptions = nil
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.controller.isActive else { return event }

            // 外部モニター投影中でメインウィンドウのテキスト入力中ならキーを奪わない
            if self.isExternal,
               let firstResp = NSApp.keyWindow?.firstResponder,
               (firstResp is NSTextView || firstResp is NSTextField) {
                return event
            }

            // 同一モニター全画面時、またはスライドショーウィンドウ自体がキーウィンドウのときにショートカットを処理
            let isSlideshowKey = (NSApp.keyWindow === self.window)
            guard !self.isExternal || isSlideshowKey else {
                // 外部投影中かつメインウィンドウ操作中は Esc だけ止めず、通常操作を妨げない
                return event
            }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // Esc で終了
            if event.keyCode == 53 {
                self.controller.stop(syncMainSelection: true)
                return nil
            }

            // 修飾キーなし操作
            if mods.isEmpty {
                switch event.keyCode {
                case 49: // Space
                    self.controller.togglePlayPause()
                    return nil
                case 123: // Left Arrow
                    self.controller.previousSlide()
                    return nil
                case 124: // Right Arrow
                    self.controller.nextSlide(manual: true)
                    return nil
                default:
                    break
                }

                if let ch = event.charactersIgnoringModifiers?.lowercased() {
                    switch ch {
                    case "x":
                        self.controller.toggleSwapOverride()
                        return nil
                    case "i":
                        self.controller.toggleNegativeOverride()
                        return nil
                    case "1": self.controller.setDisplayMode(.stereoviewCard); return nil
                    case "2": self.controller.setDisplayMode(.sbs); return nil
                    case "3": self.controller.setDisplayMode(.lrrl); return nil
                    case "4": self.controller.setDisplayMode(.dubois); return nil
                    case "5": self.controller.setDisplayMode(.colorAnaglyph); return nil
                    case "6": self.controller.setDisplayMode(.grayAnaglyph); return nil
                    case "7": self.controller.setDisplayMode(.polarized); return nil
                    case "8": self.controller.setDisplayMode(.twoD); return nil
                    default:
                        break
                    }
                }
            }

            // Cmd+1..8 でも立体視方式を切替可能にする
            if mods == .command, let ch = event.charactersIgnoringModifiers {
                switch ch {
                case "1": self.controller.setDisplayMode(.stereoviewCard); return nil
                case "2": self.controller.setDisplayMode(.sbs); return nil
                case "3": self.controller.setDisplayMode(.lrrl); return nil
                case "4": self.controller.setDisplayMode(.dubois); return nil
                case "5": self.controller.setDisplayMode(.colorAnaglyph); return nil
                case "6": self.controller.setDisplayMode(.grayAnaglyph); return nil
                case "7": self.controller.setDisplayMode(.polarized); return nil
                case "8": self.controller.setDisplayMode(.twoD); return nil
                default:
                    break
                }
            }

            return event
        }
    }

    private func removeKeyMonitor() {
        if let token = keyMonitor {
            NSEvent.removeMonitor(token)
            keyMonitor = nil
        }
    }

    func windowWillClose(_ notification: Notification) {
        onWindowClosed?()
    }
}
