//
//  ChatNavAvatar.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-nav] 会话页左上角的动态头像，占用原来系统返回键的位置：
//  - 点它改名（UIAlertController 写 SOUL.md 的 name，SoulStore.save → .soulMdChanged）
//  - 显示两层换装结果（[T-avatar-autolook]）：
//      look（时段造型）→ `soul.icon`（idle 待命图，透明底）
//      mood（状态姿态）→ `memory/AvatarStudio/moods/<mood>.png`
//        error   报错（vm.errorMessage != nil）
//        waiting 等用户回答（UserAskCenter 有本会话 pending ask）
//        working agent 处理中（vm.isProcessing）
//        happy   刚处理完 8 秒
//        idle    默认，回退 soul.icon
//    所有切图都走 spring 缩放 + 淡入过渡
//  - 隐藏返回键后保留右滑返回：ChatInteractivePopEnabler 重挂
//    interactivePopGestureRecognizer。
//

import Combine
import SwiftUI
import UIKit

struct ChatNavAvatar: View {
    /// 直径（pt）：会话页顶部大头像 44–76（默认 76，见 ChatBigFaceHeader）。
    var size: CGFloat = 32
    @EnvironmentObject private var vm: AIChatViewModel
    @ObservedObject private var asks = UserAskCenter.shared
    @State private var icon: String = SoulMetadata.default.icon
    @State private var name: String = ""
    @State private var appeared = false
    @State private var mood: AvatarMood = .idle
    @State private var moodImage: UIImage?
    @State private var motionURL: URL?
    @State private var happyUntil = Date.distantPast

    /// nanoMuse 的 `NanoMuseTones.disc`（浅 #F1EFEB；暗色用深灰）。
    private static let discColor: Color = {
        #if canImport(UIKit)
        return Color(uiColor: UIColor { tc in
            tc.userInterfaceStyle == .dark
                ? UIColor(white: 0.22, alpha: 1)
                : UIColor(red: 0.945, green: 0.937, blue: 0.922, alpha: 1)
        })
        #else
        return Color(red: 0.945, green: 0.937, blue: 0.922)
        #endif
    }()

    private let tick = Timer.publish(every: 300, on: .main, in: .common).autoconnect()
    private let second = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// 减弱动态效果：静图的呼吸/摆动全停（视频 clip 自己带动作）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breath = false

    var body: some View {
        Button(action: renameTapped) {
            ZStack {
                Circle().fill(Self.discColor)
                Group {
                    if let motionURL {
                        AvatarMotionView(url: motionURL)
                            .id("motion-" + mood.rawValue)
                    } else if let moodImage {
                        Image(uiImage: moodImage)
                            .resizable()
                            .scaledToFit()
                            .id("mood-" + mood.rawValue)
                    } else {
                        SoulIconView(icon: icon, size: size * 0.875, cornerRadius: size / 2)
                            .id("icon-" + icon)
                    }
                }
                .frame(width: size, height: size)
                .clipShape(Circle())
                .transition(.asymmetric(
                    insertion: .scale(scale: 1.18).combined(with: .opacity),
                    removal: .opacity
                ))
            }
            .frame(width: size, height: size)
            .scaleEffect(appeared ? stillScale : 0.55)
            .rotationEffect(.degrees(stillTilt))
            .offset(y: stillBob)
            .opacity(appeared ? 1 : 0)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalized("Change name"))
        .onAppear {
            reload()
            refreshMood(animated: false)
            withAnimation(.spring(response: 0.5, dampingFraction: 0.72)) { appeared = true }
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { breath = true }
            }
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            withAnimation(.spring(response: 0.55, dampingFraction: 0.8)) {
                reload()
                refreshMood(animated: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .avatarMoodsChanged)) { _ in
            refreshMood(animated: true)
        }
        .onReceive(tick) { _ in
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(second) { _ in
            if happyUntil != .distantPast, happyUntil <= Date() {
                happyUntil = .distantPast
                refreshMood(animated: true)
            }
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing { happyUntil = Date().addingTimeInterval(8) }
            refreshMood(animated: true)
        }
        .onChange(of: vm.errorMessage) { _ in refreshMood(animated: true) }
        .onChange(of: asks.asks.count) { _ in refreshMood(animated: true) }
    }

    // MARK: - 状态 → mood

    private func computeMood() -> AvatarMood {
        if vm.errorMessage != nil { return .error }
        if !asks.pendingAsks(inSession: vm.sessionId ?? "").isEmpty { return .waiting }
        if vm.isProcessing { return .working }
        if happyUntil > Date() { return .happy }
        return .idle
    }

    private func refreshMood(animated: Bool) {
        let next = computeMood()
        let video = AvatarAutoLook.motionVideo(next)
        let image: UIImage? = next == .idle ? nil : AvatarAutoLook.moodImage(next)
        // 该 mood 既没有视频也没有姿态图 → 回退 idle（视频或 soul.icon）
        let resolved: AvatarMood = (next != .idle && video == nil && image == nil) ? .idle : next
        let finalVideo = resolved == next ? video : AvatarAutoLook.motionVideo(.idle)
        let finalImage: UIImage? = resolved == next ? image : nil
        let apply = {
            self.mood = resolved
            self.motionURL = finalVideo
            self.moodImage = finalImage
        }
        if animated {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) { apply() }
        } else {
            apply()
        }
    }

    /// nanoMuse 的静图呼吸（`NanoMuseFaces.swift:470-495` 的 animatesStill）：
    /// 有视频 clip 时交给视频；静图才做整体缩放/上下/倾斜。Reduce Motion 全部停。
    private var stillAnimates: Bool { motionURL == nil && !reduceMotion }
    private var stillScale: CGFloat {
        guard stillAnimates else { return 1 }
        switch mood {
        case .working: return breath ? 1.045 : 0.985
        default: return breath ? 1.02 : 1.0
        }
    }
    private var stillBob: CGFloat { stillAnimates && mood == .working ? (breath ? -1.5 : 1.5) : 0 }
    private var stillTilt: Double { stillAnimates && mood == .waiting ? (breath ? 6 : -6) : 0 }

    private func reload() {
        let meta = SoulStore.cachedMetadata
        if icon != meta.icon { icon = meta.icon }
        name = meta.name
    }

    // MARK: - 改名

    /// toolbar item 里挂 SwiftUI `.alert` 不保证能弹（尤其 iOS 16 bar 项），
    /// 直接对顶层 VC present UIAlertController。
    private func renameTapped() {
        guard let presenter = Self.topPresenter() else { return }
        let alert = UIAlertController(title: AppLocalized("Change name"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = name
            field.placeholder = AppLocalized("Name")
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: AppLocalized("Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: AppLocalized("Save"), style: .default) { [weak alert] _ in
            self.saveName(alert?.textFields?.first?.text ?? "")
        })
        presenter.present(alert, animated: true)
    }

    private func saveName(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != name else { return }
        var file = SoulStore.load() ?? SoulFile(metadata: .default, body: "")
        file.metadata.name = trimmed
        do {
            try SoulStore.save(file)
            name = trimmed
        } catch {
            MinisToast.show(error.localizedDescription,
                            systemImage: "exclamationmark.triangle.fill")
        }
    }

    private static func topPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow
            ?? scenes.first?.keyWindow
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}

#if os(iOS)
/// [T-avatar-nav] 隐藏系统返回键（navigationBarBackButtonHidden）后，
/// `interactivePopGestureRecognizer` 默认处于禁用状态。本视图在同一 responder
/// 链上找到 UINavigationController，给它挂一个自己的 delegate 重新启用右滑返回；
/// 只在栈深 > 1 时放行（根页不放行，避免 root 上误触发）。
struct ChatInteractivePopEnabler: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { EnablerView() }
    func updateUIView(_ uiView: UIView, context: Context) {}

    final class EnablerView: UIView, UIGestureRecognizerDelegate {
        private let popDelegate = PopDelegate()
        private let fullScreenPan = UIPanGestureRecognizer()
        private weak var attachedNav: UINavigationController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil, let nav = findNav() else { return }
            popDelegate.nav = nav
            if nav.interactivePopGestureRecognizer?.delegate !== popDelegate {
                nav.interactivePopGestureRecognizer?.delegate = popDelegate
            }
            nav.interactivePopGestureRecognizer?.isEnabled = true
            attachFullScreenPan(to: nav)
        }

        /// [T-fullscreen-swipe-back] 全屏右滑返回：不限左边缘，任意位置横向右滑即可 pop。
        /// 挂在 UINavigationController 的根视图上；只认右滑（纵向滚动 / 左滑不拦，交还列表）。
        private func attachFullScreenPan(to nav: UINavigationController) {
            guard attachedNav !== nav else { return }
            fullScreenPan.addTarget(self, action: #selector(handleFullScreenPan(_:)))
            fullScreenPan.delegate = self
            fullScreenPan.maximumNumberOfTouches = 1
            if let edge = nav.interactivePopGestureRecognizer {
                fullScreenPan.require(toFail: edge)
            }
            nav.view.addGestureRecognizer(fullScreenPan)
            attachedNav = nav
        }

        @objc private func handleFullScreenPan(_ g: UIPanGestureRecognizer) {
            guard g.state == .ended, let nav = attachedNav, nav.viewControllers.count > 1 else { return }
            let t = g.translation(in: g.view)
            let v = g.velocity(in: g.view)
            if t.x > 100 || v.x > 800 {
                nav.popViewController(animated: true)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === fullScreenPan else { return true }
            guard let nav = attachedNav, nav.viewControllers.count > 1 else { return false }
            let v = gestureRecognizer.velocity(in: gestureRecognizer.view)
            // 横向右滑才算返回；纵向/左滑/斜滑都交还列表
            return v.x > 0 && v.x > abs(v.y) * 2.0
        }

        private func findNav() -> UINavigationController? {
            var responder: UIResponder? = self
            while let r = responder {
                if let nav = r as? UINavigationController { return nav }
                responder = r.next
            }
            return nil
        }
    }

    final class PopDelegate: NSObject, UIGestureRecognizerDelegate {
        weak var nav: UINavigationController?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (nav?.viewControllers.count ?? 0) > 1
        }
    }
}
#endif
