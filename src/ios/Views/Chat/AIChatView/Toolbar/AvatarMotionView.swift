//
//  AvatarMotionView.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-motion] 头像的循环短视频（`memory/AvatarStudio/motion/<mood>.mp4`，
//  nanoMuse 同款静音循环）——AVPlayerLayer 铺满方形，AVPlayerLooper 无缝循环。
//  文件不存在时调用方显示静态 mood 图（ChatNavAvatar 的 fallback）。
//

import AVFoundation
import SwiftUI
import UIKit

struct AvatarMotionView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .clear
        // 不允许拦截触摸：它在 ChatNavAvatar 的 Button label 里，吞点会点不到改名。
        v.isUserInteractionEnabled = false
        v.set(url: url)
        return v
    }

    func updateUIView(_ uiView: PlayerView, context: Context) {
        uiView.set(url: url)
    }

    static func dismantleUIView(_ uiView: PlayerView, coordinator: ()) {
        uiView.stop()
    }

    final class PlayerView: UIView {
        private var queue: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var currentURL: URL?
        private var foregroundObserver: NSObjectProtocol?

        override init(frame: CGRect) {
            super.init(frame: frame)
            // 切后台再回来 AVPlayer 不会自己续播：回前台时补一次 play()。
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, let q = self.queue, q.timeControlStatus != .playing else { return }
                q.play()
            }
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            if let o = foregroundObserver { NotificationCenter.default.removeObserver(o) }
        }

        override class var layerClass: AnyClass { AVPlayerLayer.self }
        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

        func set(url: URL) {
            guard currentURL != url || queue == nil else { return }
            stop()
            currentURL = url
            let item = AVPlayerItem(url: url)
            let q = AVQueuePlayer(playerItem: item)
            q.isMuted = true
            q.actionAtItemEnd = .advance
            queue = q
            looper = AVPlayerLooper(player: q, templateItem: item)
            playerLayer.player = q
            playerLayer.videoGravity = .resizeAspect
            q.play()
        }

        func stop() {
            queue?.pause()
            playerLayer.player = nil
            looper = nil
            queue = nil
            currentURL = nil
        }
    }
}
