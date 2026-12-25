//
//  ChatNavAvatar.swift
//  Minis - chat page (AIChatView)
//
//  [T-avatar-nav] 会话页顶部居中的大头像（[T-avatar-bigface] ChatBigFaceHeader，44–76pt，默认 76）：
//  - 点它弹「头像工作室」sheet（6 槽位自传视频 + 头像大小）；改名只走 设置 → Soul
//  - 显示两层换装结果（[T-avatar-autolook]）：
//      look（时段造型）→ `soul.icon`（idle 待命图，透明底）
//      mood（状态姿态）→ `memory/AvatarStudio/moods/<mood>.png`
//        error   报错（vm.errorMessage != nil）
//        waiting 等用户回答（UserAskCenter 有本会话 pending ask）
//        working agent 处理中（vm.isProcessing）
//        happy   刚处理完 8 秒
//        idle    默认，回退 soul.icon
//    所有切图都走 spring 缩放 + 淡入过渡
//  - 隐藏系统返回键后恢复右滑返回（系统手势）：ChatInteractivePopEnabler 重挂
//    interactivePopGestureRecognizer。
//

import Combine
import SwiftUI
import UIKit

struct ChatNavAvatar: View {
    /// 直径（pt）：会话页顶部大头像 44–76（默认 76，见 ChatBigFaceHeader）；消息头小头像 22。
    var size: CGFloat = 32
    /// 给了就由调用方处理点击（消息头小头像 → 打开 Soul 设置）；nil 时点击弹头像工作室。
    var onTap: (() -> Void)? = nil
    @EnvironmentObject private var vm: AIChatViewModel
    @ObservedObject private var asks = UserAskCenter.shared
    @State private var icon: String = SoulMetadata.default.icon
    @State private var appeared = false
    @State private var mood: AvatarMood = .idle
    @State private var moodImage: UIImage?
    @State private var motionURL: URL?
    /// 视频文件的 mtime+size 戳：自传文件路径固定（own-<mood>.mp4；默认与待命共用 own-idle），
    /// 替换内容后 URL 不变，必须靠它让 SwiftUI 重建 AvatarMotionView（否则播放器不重载）。
    @State private var motionKey: String = ""
    /// 每次 `.avatarMoodsChanged` 自增：即使新文件 mtime+size 与旧文件恰好相同，也能让播放器重建。
    @State private var moodGeneration: Int = 0
    @State private var happyUntil = Date.distantPast
    @State private var showStudio = false


    /// 所有头像实例共用一个发布者：消息头里每个回合都有一个小头像，逐实例建 Timer 太浪费。
    private static let tick = Timer.publish(every: 300, on: .main, in: .common).autoconnect()
    private static let second = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// 减弱动态效果：静图的呼吸/摆动全停（视频 clip 自己带动作）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breath = false

    /// 玻璃底。
    private var avatarGlass: some View {
        // 全局液态玻璃：仓库统一的 floatingGlass（iOS 26 glassEffect，<26 thinMaterial）。
        Color.clear
            .frame(width: size, height: size)
            .floatingGlass(Circle())
    }

    private var avatarIconSize: CGFloat { size * 0.875 }
    private var avatarIconRadius: CGFloat { size / 2 }

    private var avatarTransition: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 1.18).combined(with: .opacity),
            removal: .opacity
        )
    }

    /// 视频 / 静图 / 图标三种内容之一。
    @ViewBuilder
    private var avatarContentBody: some View {
        if let motionURL {
            AvatarMotionView(url: motionURL)
                .id("motion-\(mood.rawValue)-\(motionKey)-\(moodGeneration)")
        } else if let moodImage {
            Image(uiImage: moodImage)
                .resizable()
                .scaledToFit()
                .id("mood-\(mood.rawValue)-\(moodGeneration)")
        } else {
            SoulIconView(icon: icon, size: avatarIconSize, cornerRadius: avatarIconRadius)
                .id("icon-\(icon)")
        }
    }

    private var avatarContent: some View {
        avatarContentBody
            .frame(width: size, height: size)
            .clipShape(Circle())
            .transition(avatarTransition)
    }

    /// 视觉层：玻璃底 + 内容 + 姿态变换。
    private var avatarVisual: some View {
        let scale: CGFloat = appeared ? stillScale : 0.55
        let tilt: Double = stillTilt
        let bob: CGFloat = stillBob
        let alpha: Double = appeared ? 1 : 0
        return ZStack {
            avatarGlass
            avatarContent
        }
        .frame(width: size, height: size)
        .scaleEffect(scale)
        .rotationEffect(.degrees(tilt))
        .offset(y: bob)
        .opacity(alpha)
    }

    /// 交互层：点击、无障碍、工作室 sheet。
    private var avatarWithGestures: some View {
        avatarVisual
        .contentShape(Circle())
        .onTapGesture {
            if let onTap { onTap() } else { showStudio = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(AppLocalized("Avatar Studio"))
        .sheet(isPresented: $showStudio) { studioSheet }
    }

    var body: some View {
        avatarWithGestures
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
            moodGeneration &+= 1
            refreshMood(animated: true)
        }
        .onReceive(Self.tick) { _ in
            AvatarAutoLook.shared.checkIfNeeded()
        }
        .onReceive(Self.second) { _ in
            // 正在播的视频文件被外部删掉（例如「文件」App 删了 motion/own-idle.mp4）：
            // 每秒对一次存在性，失效就立刻重算（回落到默认视频 / 静图）。
            if let u = motionURL, !FileManager.default.fileExists(atPath: u.path) {
                refreshMood(animated: true)
            }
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
        // 按本会话还在 pending 的 ask 数监听，不能数 `asks.asks.count`：
        // 回答/超时是原地改同一个 key 的 state，字典条目数不变，等态头像会一直卡到整轮 run 结束。
        .onChange(of: pendingAskCount) { _ in refreshMood(animated: true) }
        .onChange(of: vm.sessionId) { _ in refreshMood(animated: true) }
        // 切换「减弱动态效果」时立刻重算媒体（内置视频 ⇄ 静图）。
        .onChange(of: reduceMotion) { _ in refreshMood(animated: false) }
    }

    /// 本会话仍待用户回答的 ask 数（`computeMood` 判 waiting 的同一口径）。
    private var pendingAskCount: Int {
        asks.pendingAsks(inSession: vm.sessionId ?? "").count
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
        var (video, image) = media(for: next)
        // 该 mood 既没有视频也没有姿态图 → 回退 idle（视频 / 姿态图 / soul.icon）
        var resolved = next
        if next != .idle && video == nil && image == nil {
            resolved = .idle
            (video, image) = media(for: .idle)
        }
        let finalVideo = video
        let finalImage = image
        let finalKey = Self.fileStamp(finalVideo)
        let apply = {
            self.mood = resolved
            self.motionURL = finalVideo
            self.motionKey = finalKey
            self.moodImage = finalImage
        }
        if animated {
            withAnimation(.spring(response: 0.45, dampingFraction: 0.78)) { apply() }
        } else {
            apply()
        }
    }

    /// 某个 mood 该放什么：自己上传的 clip → 自动换装产物（视频 → 姿态图）→
    /// App 内置那一套（减弱动态效果时只放静图）→ soul.icon。有视频就只放视频。
    private func media(for mood: AvatarMood) -> (video: URL?, image: UIImage?) {
        if let video = AvatarAutoLook.motionVideo(mood) { return (video, nil) }
        if let image = AvatarAutoLook.moodImage(mood) { return (nil, image) }
        if !reduceMotion, let bundled = AvatarAutoLook.bundledMotionVideo(mood) { return (bundled, nil) }
        if let bundled = AvatarAutoLook.bundledMoodImage(mood) { return (nil, bundled) }
        return (nil, nil)
    }

    /// 文件戳（mtime + size）：内容被替换（同路径重写）时它变，视图 id 跟着变。
    private static func fileStamp(_ url: URL?) -> String {
        guard let url else { return "" }
        let attr = try? FileManager.default.attributesOfItem(atPath: url.path)
        let mtime = (attr?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attr?[.size] as? NSNumber)?.intValue ?? 0
        return "\(mtime)-\(size)"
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
    }

    /// 点头像弹出的小卡片：按内容自适应高度（iOS 18+ 用 fitted；老系统退回半屏/全屏两档），
    /// 不全屏铺满。
    @ViewBuilder
    private var studioSheet: some View {
        let content = NavigationStack {
            AvatarStudioView()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(AppLocalized("Done")) { showStudio = false }
                    }
                }
        }
        if #available(iOS 18.0, *) {
            content
                .presentationSizing(.fitted)
                .presentationDragIndicator(.visible)
        } else {
            content
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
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

    final class EnablerView: UIView {
        private let popDelegate = PopDelegate()
        private weak var attachedNav: UINavigationController?
        private weak var originalDelegate: UIGestureRecognizerDelegate?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { detach(); return }
            guard let nav = findNav() else { return }
            attach(nav)
        }

        private func attach(_ nav: UINavigationController) {
            guard attachedNav !== nav else { return }
            popDelegate.nav = nav
            if let gesture = nav.interactivePopGestureRecognizer {
                if gesture.delegate !== popDelegate { originalDelegate = gesture.delegate }
                gesture.delegate = popDelegate
                gesture.isEnabled = true
            }
            attachedNav = nav
        }

        /// 页面离开时把系统原来的 delegate 还回去——别把同一导航栈里后续页面的返回手势也一直接管着。
        private func detach() {
            defer {
                popDelegate.nav = nil
                attachedNav = nil
                originalDelegate = nil
            }
            guard let nav = attachedNav, let gesture = nav.interactivePopGestureRecognizer else { return }
            if gesture.delegate === popDelegate { gesture.delegate = originalDelegate }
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
